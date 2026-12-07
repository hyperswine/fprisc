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

import Data.List (foldl', isPrefixOf)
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
  { bRuns :: [Int], -- instruction counts between boundaries; n runs = n-1 boundaries inside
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
    bmap = M.fromList [(l, Blk (runs 0 ins) succs exits) | StreamBlock l ins succs exits <- blocks]
    runs n [] = [n]
    runs n (t : rest)
      | tReset t = (n + tCost t) : runs 0 rest
      | otherwise = runs (n + tCost t) rest
    -- the longest run from a block's start to the first boundary or exit
    maxTab = foldl' (\m l -> fst (visit S.empty m l)) M.empty names
    visit grey m l
      | Just v <- M.lookup l m = (m, v)
      | S.member l grey = (m, Nothing)
      | otherwise = case M.lookup l bmap of
          Nothing -> (m, Just 0)
          Just b ->
            let r1 = case bRuns b of (r : _) -> r; [] -> 0
             in if length (bRuns b) > 1
                  then (M.insert l (Just r1) m, Just r1)
                  else
                    let (m1, v) = succMax (S.insert l grey) m b
                        r = fmap (r1 +) v
                     in (M.insert l r m1, r)
    succMax grey m b
      | null (bSuccs b) = (m, Just 0)
      | otherwise =
          let step (mm, acc) s = let (mm1, v) = visit grey mm s in (mm1, v : acc)
              (m1, vs) = foldl' step (m, []) (bSuccs b)
           in (m1, maximumM vs)
    maxFrom l = M.findWithDefault (Just 0) l maxTab
    maximumM ms = if any (== Nothing) ms then Nothing else Just (maximum (0 : [v | Just v <- ms]))
    afterResets =
      sequence
        [ seg
          | (_, b) <- M.toList bmap,
            length (bRuns b) > 1,
            let inner = init (drop 1 (bRuns b)),
            seg <- map Just inner ++ [fmap (last (bRuns b) +) (if null (bSuccs b) then Just 0 else maximumM (map maxFrom (bSuccs b)))]
        ]
    segMax = do
      entry <- maxFrom "%entry"
      rest <- afterResets
      pure (maximum (entry : rest))
    -- the longest run from a block's start to an exit with no boundary on the way
    tailTab = foldl' (\m l -> fst (tvisit S.empty m l)) M.empty names
    tvisit grey m l
      | Just v <- M.lookup l m = (m, v)
      | S.member l grey = (m, Left ()) -- a cycle: unbounded unless a boundary cuts it (checked by segMax)
      | otherwise = case M.lookup l bmap of
          Nothing -> (m, Right Nothing)
          Just b
            | length (bRuns b) > 1 -> (M.insert l (Right Nothing) m, Right Nothing) -- a boundary inside: no boundary-free path to an exit starts here
            | otherwise ->
                let r1 = case bRuns b of (r : _) -> r; [] -> 0
                    step (mm, acc) s = let (mm1, v) = tvisit (S.insert l grey) mm s in (mm1, v : acc)
                    (m1, vs) = foldl' step (m, []) (bSuccs b)
                    here = [r1 | bExit b]
                    r = case sequence vs of
                      Left () -> Left ()
                      Right rs -> Right (case here ++ [r1 + v | Just v <- rs] of [] -> Nothing; xs -> Just (maximum xs))
                 in (M.insert l r m1, r)
    tailFrom l = M.findWithDefault (Right Nothing) l tailTab
    exitTail = case segMax of
      Nothing -> Nothing
      Just _ ->
        let starts = tailFrom "%entry" : [tailOf b | (_, b) <- M.toList bmap, length (bRuns b) > 1]
            tailOf b = case sequence (map tailFrom (bSuccs b)) of
              Left () -> Left ()
              Right rs -> Right (case [last (bRuns b) | bExit b] ++ [last (bRuns b) + v | Just v <- rs] of [] -> Nothing; xs -> Just (maximum xs))
         in case sequence starts of
              Left () -> Nothing
              Right rs -> Just (maximum (0 : [v | Just v <- rs]))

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
  mapM (\(l, i) -> do rest <- runFrom l (i + 1)
                      pure (itemCost l i + rest + (if S.member (l, i) firsts then prefix else 0))) ticks
  where
    names = [l | StreamBlock l _ _ _ <- blocks]
    bmap = M.fromList [(l, ins) | StreamBlock l ins _ _ <- blocks]
    itemsOf l = M.findWithDefault [] l bmap
    itemCost l i = tCost (fst (itemsOf l !! i))
    succMap = M.fromList [(l, succs) | StreamBlock l _ succs _ <- blocks]
    ticks = [(l, i) | StreamBlock l ins _ _ <- blocks, (i, (_, True)) <- zip [0 :: Int ..] ins]
    -- within one block: the tick-free cost from item i, and whether the run
    -- reaches the block's end (False: a tick stops it)
    runIn l i = case break snd (drop i (itemsOf l)) of
      (free, rest) -> (sum (map (tCost . fst) free), null rest)
    -- the longest tick-free run from a block's start to a tick or an exit,
    -- memoised; Nothing on a cycle with no tick
    startTab = foldl' (\m l -> fst (visit S.empty m l)) M.empty names
    visit grey m l
      | Just v <- M.lookup l m = (m, v)
      | S.member l grey = (m, Nothing)
      | otherwise =
          let (cost, open) = runIn l 0
           in if not open then (M.insert l (Just cost) m, Just cost)
              else
                let step (mm, acc) s' = let (mm1, v) = visit (S.insert l grey) mm s' in (mm1, v : acc)
                    (m1, vs) = foldl' step (m, []) (M.findWithDefault [] l succMap)
                    r = if any (== Nothing) vs then Nothing else Just (cost + maximum (0 : [v | Just v <- vs]))
                 in (M.insert l r m1, r)
    startOf l = M.findWithDefault (Just 0) l startTab
    runFrom l i =
      let (cost, open) = runIn l i
       in if not open then Just cost
          else do vs <- mapM startOf (M.findWithDefault [] l succMap)
                  pure (cost + maximum (0 : vs))
    -- the ticks the entry reaches without crossing another tick
    firsts = reach S.empty S.empty ["%entry"]
      where
        reach _ acc [] = acc
        reach seen acc (l : rest)
          | S.member l seen = reach seen acc rest
          | otherwise = case [i | (i, (_, True)) <- zip [0 :: Int ..] (itemsOf l)] of
              i : _ -> reach (S.insert l seen) (S.insert (l, i) acc) rest
              [] -> reach (S.insert l seen) acc (M.findWithDefault [] l succMap ++ rest)
