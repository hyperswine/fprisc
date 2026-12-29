-- Intent: actor scenarios, played on every kind of host with many schedules, and each
-- thing that was seen held against what the model allows (ActorModel.hs). First comes the
-- corpus of faults found before, then generated scenarios: the same on every push, and a
-- night's own by its run number. What fails is made smaller and written down, so that it
-- can be played again.
module Main (main) where

import Control.Concurrent (myThreadId, setNumCapabilities, throwTo)
import Control.Exception (evaluate)
import Control.Monad
import Data.Data (Data, gmapQ)
import Data.List (intercalate, isPrefixOf, nub, partition, sort, sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (isNothing)
import qualified Data.Set as Set
import GHC.Clock (getMonotonicTime)
import GHC.Conc (getNumProcessors)
import Numeric (showFFloat)
import System.Directory
import System.Environment
import System.Exit
import System.FilePath
import System.IO
import System.Posix.Signals (Handler (CatchOnce), installHandler, sigTERM)
import Text.Read (readMaybe)
import ActorModel
import ActorPlayers
import ActorScenarios
import ActorSelfTest
import Process (pool)

-- `Broken`: only the runtimes with a fault put into them, which a night plays at its end
data Campaign = Push | Nightly Int | Again FilePath | Broken deriving (Eq, Show)

-- ---- what to play --------------------------------------------------------------------

-- Scenarios of a kind, how often each is played on `one`, and which other players get so
-- many of those that always came to an end there, and how often.
data Block = Block { kind :: Kind, firsts :: [Int], often :: Int, onwards :: [(String, Int, Int)] }

plan :: Campaign -> [Block]
plan campaign = case campaign of
  Push -> [ Block k [n .. n + 99] 60 (if n == 0 then racing 10 5 else []) | (k, n) <- blocks 4 0 ]
  Nightly run -> [ Block k [n .. n + 99] 250 (if n `mod` 400 == 0 then racing 20 10 else []) | (k, n) <- blocks 20 (run * 10000) ]
  _ -> []
  where
    -- a crowd's outcomes take longest to judge
    blocks many from = [(k, from + 100 * i) | i <- [0 .. many - 1], k <- [minBound .. maxBound], k /= Crowd || i `mod` 4 == 0]
    racing native sol = [("shaken", 100, native), ("plain", 100, native), ("sol", 40, sol)]

-- What boards play: these numbers of every kind, so often. All in one image, for each
-- takes the compilers twelve seconds. An actor that has ended keeps some hundred bytes,
-- so a board's memory is full after twenty thousand runs.
aboard :: Campaign -> [(String, [Int], Int)]
aboard campaign = case campaign of
  Push -> [("rv32", [0 .. 19], 20)]
  Nightly run -> [(b, [run * 10000 + 5000 + 40 * i .. run * 10000 + 5000 + 40 * i + 39], 40) | (i, b) <- zip [0 ..] ["rv32", "rv64", "rv32x2", "rv64x2"]]
  _ -> []

-- how often a scenario that is played for itself is played: one of the corpus, or a
-- smaller one of one that failed
closely :: Player -> Int
closely p = case title p of { "one" -> 400; "sol" -> 40; name | "rv" `isPrefixOf` name -> 100; _ -> 200 }

-- ---- judging ---------------------------------------------------------------------------

data Fault
  = Wrong Verdict [[String]]   -- what was said, when the contract does not allow it, or the judge gave up
  | Lost Loss
  deriving (Eq, Show)
-- `called`: the scenario's kind and number, or its file in the corpus
data Finding = Finding { who :: Player, what :: Int, called :: String, scenario :: Scenario, at :: Maybe Run, fault :: Fault }

-- what a player did: scenarios, runs, different outcomes, outcomes not decided
-- (counted at once: a count left for later would keep all that a player printed)
data Tally = Tally { player :: !String, of' :: !String, scenarios, runs, distinct, undecided :: !Int, took :: !Double }

-- Every scenario so many times, each different outcome judged once.
session :: Int -> Player -> (String, Int -> String) -> FilePath -> [(Int, Scenario)] -> Int -> Int -> IO (Tally, [Finding], [Run])
session limit p (label', naming) stem cases from times = do
  begun <- getMonotonicTime
  (rows, losses) <- if null cases then pure ([], []) else play p stem cases from times
  let byNumber = Map.fromList cases
      first = Map.elems (Map.fromListWith (\_ old -> old) [((number r, seen r), r) | r <- rows])
  -- What is not allowed takes a whole search to refuse. Where everything is wrong some
  -- of it will do: the rest counts as undecided.
  let judging _ [] = pure ([], [])
      judging 0 rest = pure ([], rest)
      judging left (r : rest) = do
        v <- evaluate (judge (host p) limit (byNumber Map.! number r) (seen r))
        (given', left') <- judging (if v == Allowed then left else left - 1 :: Int) rest
        pure ([Finding p (number r) (naming (number r)) (byNumber Map.! number r) (Just r) (Wrong v (seen r)) | v /= Allowed] ++ given', left')
  (given, unjudged) <- judging 20 first
  ended <- getMonotonicTime
  let open = [() | Finding { fault = Wrong Undecided _ } <- given] ++ map (const ()) unjudged
      gone = [Finding p n (if n < 0 then label' ++ ", after the last run" else naming n) (Map.findWithDefault (Scenario []) n byNumber) Nothing (Lost l) | l <- losses, let n = case l of { Behind k _ -> k; Died (Just (k, _)) _ _ -> k; Died Nothing _ _ -> -1 }]
  tally <- evaluate (Tally (title p) label' (length cases) (length rows) (length first) (length open) (ended - begun))
  let found = [f | f <- given, not (fault f `isA` Undecided)] ++ gone
  _ <- evaluate (length found)
  pure (tally, found, rows)
  where isA f v = case f of { Wrong v' _ -> v == v'; _ -> False }

-- the scenarios in which somebody was still waiting in the end
waits :: [Run] -> Set.Set Int
waits rows = Set.fromList [number r | r <- rows, any ((== ["stuck"]) . take 1 . reverse) (seen r)]

-- ---- the corpus --------------------------------------------------------------------------

-- a scenario in a file of its own, after comments and perhaps how it was played
data Kept = Kept { name :: String, told :: Maybe (String, Int, Int, Int), kept :: Scenario }

load :: FilePath -> IO Kept
load path = do
  text <- readFile path
  let (said, body) = partition ("played: " `isPrefixOf`) (filter (not . ("#" `isPrefixOf`)) (lines text))
      how = case map words said of { [_, p, a, b, c] : _ -> (,,,) p <$> readMaybe a <*> readMaybe b <*> readMaybe c; _ -> Nothing }
  maybe (die (path ++ " is not a scenario")) (pure . Kept (takeBaseName path) how) (readMaybe (unlines body))

corpus :: FilePath -> IO [Kept]
corpus root = listDirectory folder >>= mapM (load . (folder </>)) . sort . filter ((== ".txt") . takeExtension)
  where folder = root </> home </> "corpus"

-- First on `one`; the rest are jobs for the others. One that races waits half a minute
-- for each run that comes to no end, so it gets no scenario with such runs.
rehearse :: Int -> FilePath -> [Player] -> [Kept] -> IO ([(Tally, [Finding])], [IO (Tally, [Finding])])
rehearse limit out ps ks = do
  calm <- mapM (`play'` cases) first
  let open = Set.unions (map (waits . snd) calm)
  pure (map fst calm, [fst <$> play' p [c | c@(n, _) <- cases, chosen p || n `Set.notMember` open] | p <- others])
  where
    cases = zip [1 ..] (map kept ks)
    naming n = "corpus " ++ concat [name k | (i, k) <- zip [1 ..] ks, i == n]
    play' p some = (\(t, fs, rows) -> ((t, fs), rows)) <$> session limit p ("corpus", naming) (out </> "cases" </> "corpus-" ++ title p) some 0 (closely p)
    (first, others) = partition ((== "one") . title) ps

-- ---- smaller failures ----------------------------------------------------------------------

-- The smallest scenario found that still fails on that player, and how. All that a
-- scenario can be cut down to is played at once.
shrink :: Double -> FilePath -> [Player] -> Finding -> IO Finding
shrink closing out ps = go (0 :: Int)
  where
    go k f = do
      now <- getMonotonicTime
      let cuts = zip [1 ..] (take 400 (nub (smaller (scenario f))))
          stem = out </> "trials" </> filed f ++ "-" ++ show k
      if now > closing || null cuts || null (steps (scenario f)) then pure f else do
        calm <- if chosen (who f) then pure Set.empty else do
          rows <- forM [p | p <- ps, title p == "one"] (\p -> fst <$> play p (stem ++ "-first") cuts 0 60)
          pure (waits (concat rows))
        (_, found, _) <- session 30000 (who f) ("", const (called f)) stem [c | c@(n, _) <- cuts, n `Set.notMember` calm] 0 (closely (who f) `div` 2)
        case sortOn (weight . scenario) [g | g <- found, what g >= 0, alike (fault g) (fault f)] of
          g : _ | weight (scenario g) < weight (scenario f) -> go (k + 1) g
          _ -> pure f
    alike a b = case (a, b) of { (Wrong _ _, Wrong _ _) -> True; (Lost (Behind _ _), Lost (Behind _ _)) -> True; (Lost Died {}, Lost Died {}) -> True; _ -> False }
    steps (Scenario parts) = concat [own | Part _ own <- parts]
    weight :: Data a => a -> Int
    weight x = 1 + sum (gmapQ weight x)

filed :: Finding -> String
filed f = title (who f) ++ "-" ++ map (\c -> if c `elem` " ," then '-' else c) (called f)

-- A run goes on from what the process has built up before it. So the one to write down
-- is one of this scenario alone, counted from the first: `again` can have just that.
alone :: FilePath -> Finding -> IO Finding
alone out f = case at f of
  Nothing -> pure f
  Just _ -> do
    (_, found, _) <- session 30000 (who f) ("", const (called f)) (out </> "trials" </> filed f ++ "-alone") [(1, scenario f)] 0 (closely (who f))
    pure (case sortOn (fmap turn . at) [g | g@Finding { fault = Wrong _ _ } <- found] of { g : _ -> g; [] -> f })

-- a failure as a file like the corpus's, and what to say of it
written :: FilePath -> Finding -> Finding -> IO [String]
written out original small = do
  createDirectoryIfMissing True (takeDirectory path)
  writeFile path (unlines (map ("# " ++) (("Intent: " ++ headline) : account) ++ played ++ pretty (scenario small)))
  -- A default Sol check deletes its temporary directory. Preserve the
  -- complete replay in the failure log too, even without FPR_ASSURANCE_OUT.
  pure ([headline] ++ map ("  " ++) account ++ ["  kept as " ++ path] ++ played ++ pretty (scenario small))
  where
    path = out </> "regressions" </> filed original <.> "txt"
    headline = "found by the actor check (tests/assurance/Actors.hs), " ++ called original ++ " on " ++ title (who original)
    played = [unwords ["played:", title (who small), show (number r), show (turn r), show (digest r)] | Just r <- [at small]]
    Scenario parts = scenario small
    account = case fault small of
      Wrong v saw -> (if v == Forbidden then "The contract does not allow this:" else "The judge gives up on this:")
        : concat [["  actor " ++ show i ++ ", " ++ show p, "    " ++ intercalate "; " words'] | (i, p, words') <- zip3 [0 :: Int ..] parts saw]
      Lost (Behind _ n) -> [show n ++ " actors were left behind that nobody ends."]
      Lost (Died _ how last') -> ["The program ended (" ++ show how ++ "): " ++ last']
    pretty s = let Scenario ps = s in "Scenario" : [(if i == (0 :: Int) then "  [ " else "  , ") ++ show p | (i, p) <- zip [0 ..] ps] ++ ["  ]"]

-- ---- running it -------------------------------------------------------------------------------

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  me <- myThreadId
  _ <- installHandler sigTERM (CatchOnce (throwTo me (ExitFailure 143))) Nothing
  args <- getArgs
  wide <- min 4 <$> getNumProcessors
  (out, campaign, only) <- case args of
    [path, "--push"] -> pure (path, Push, Nothing)
    path : "--nightly" : n : [] | Just k <- readMaybe n, k > 0 -> pure (path, Nightly k, Nothing)
    [path, "--planted"] -> pure (path, Broken, Nothing)
    path : "--again" : file : rest | length rest < 2 -> pure (path, Again file, case rest of { [p] -> Just p; _ -> Nothing })
    _ -> die "usage: Actors.hs OUT (--push | --nightly RUN | --planted | --again SCENARIO-FILE [PLAYER])"
  root <- getCurrentDirectory
  out' <- makeAbsolute out
  setNumCapabilities wide
  mapM_ (createDirectoryIfMissing True . (out' </>)) ["cases", "trials"]
  entries <- concat <$> mapM (listDirectory . (out' </>)) ["cases", "trials"]
  unless (null entries) $ die ("choose an empty output directory: " ++ out')
  begun <- getMonotonicTime
  every <- playersHere 600 root root out'
  let here = [p | p <- every, isNothing (missing p), maybe True (== title p) only || title p == "one"]
      wanted = case campaign of
        Again _ -> [p | p <- here, not ("rv" `isPrefixOf` title p) || only == Just (title p)]
        Broken -> []
        _ -> [p | p <- here, title p `elem` ("one" : [t | (t, _, _) <- concatMap onwards (plan campaign)] ++ [t | (t, _, _) <- aboard campaign])]
  built <- pool wide [(,) p <$> build p | p <- wanted]
  forM_ built $ \(p, trouble) -> forM_ trouble (\why -> die ("the player " ++ title p ++ " does not build\n" ++ why))
  case campaign of
    Again file -> again out' wanted =<< load file
    Broken -> do
      tried <- broken root out' wide
      forM_ tried $ \(what', how) -> putStrLn ((if null how then "NOT CAUGHT: " else "caught: ") ++ what' ++ concat [" (" ++ h ++ ")" | h <- take 1 how])
      when (any (null . snd) tried) $ exitWith (ExitFailure 1)
    _ -> campaigned root out' wide begun campaign every wanted

campaigned :: FilePath -> FilePath -> Int -> Double -> Campaign -> [Player] -> [Player] -> IO ()
campaigned root out wide begun campaign every ps = do
  let limit = if campaign == Push then 30000 else 100000
      one = case [p | p <- ps, title p == "one"] of { p : _ -> p; [] -> error "nobody to choose the schedules" }
      small = case campaign of { Nightly run -> [run * 10000 .. run * 10000 + 299]; _ -> [0 .. 79] }
      say what' = getMonotonicTime >>= \now -> putStrLn (showFFloat (Just 0) (now - begun) "" ++ " s  " ++ what')
  permitted <- selfTest wide small
  -- how much of what may happen does happen
  (rows, _) <- play one (out </> "cases" </> "small") [(n, s) | (n, (s, _)) <- Map.toList permitted] 0 400
  let met = Map.fromListWith Set.union [(number r, Set.singleton (seen r)) | r <- rows]
      possible = sum [Set.size set | (_, set) <- Map.elems permitted]
      seen' = sum [Set.size (Set.intersection set (Map.findWithDefault Set.empty n met)) | (n, (_, set)) <- Map.toList permitted]
  say ("the judge agrees with every outcome of " ++ show (Map.size permitted) ++ " small scenarios counted; of the " ++ show possible ++ " that may come on one hart, " ++ show seen' ++ " came")
  when (2 * seen' < possible) $ die "the schedules are too tame: less than half of what may come came"
  -- the same run number is the same run
  let same = [(n, scenarioFor k n) | k <- [minBound .. maxBound], n <- take 1 (concat [firsts b | b <- plan campaign, kind b == k])]
  before <- play one (out </> "cases" </> "twice-a") same 0 40
  after <- play one (out </> "cases" </> "twice-b") same 0 40
  unless (before == after && length (fst before) == 40 * length same) $ die ("the same runs came out differently the second time: see " ++ out </> "cases" </> "twice-*")
  (known, onOthers) <- corpus root >>= rehearse limit out ps
  finished <- pool wide $ map (fmap (: [])) onOthers ++ [ do
      let key k n = 10 * n + fromEnum k
          naming n = let (a, b) = n `divMod` 10 in show (toEnum b :: Kind) ++ " " ++ show a
          cases = [(key k n, scenarioFor k n) | n <- numbers, k <- [minBound .. maxBound]]
          stem = out </> "cases" </> "every-" ++ t
      open <- if chosen p then pure Set.empty else waits . fst <$> play one (stem ++ "-first") cases 0 60
      (tally, found, _) <- session limit p ("every", naming) stem [c | c@(n, _) <- cases, n `Set.notMember` open] 0 times
      pure [(tally, found)]
    | (t, numbers, times) <- aboard campaign, p <- ps, title p == t ] ++ [ do
      let label' = show (kind b)
          naming n = label' ++ " " ++ show n
          stem p = out </> "cases" </> label' ++ concat ["-" ++ show n | n <- take 1 (firsts b)] ++ "-" ++ title p
          cases = [(n, scenarioFor (kind b) n) | n <- firsts b]
      (tally, found, rows') <- session limit one (label', naming) (stem one) cases 0 (often b)
      let open = waits rows'
          lasting = [c | c@(n, _) <- cases, n `Set.notMember` open]
      more <- forM [(p, n, times) | (t, n, times) <- onwards b, p <- ps, title p == t] $ \(p, n, times) ->
        (\(t, fs, _) -> (t, fs)) <$> session limit p (label', naming) (stem p) (take n lasting) 0 times
      pure ((tally, found) : more)
    | b <- plan campaign ]
  let results = known ++ concat finished
      slowest = take 3 (sortOn (negate . took) (map fst (concat finished)))
      findings = concatMap snd results
      tallies = map fst results
      total f = sum (map f tallies)
  say (show (total runs) ++ " runs, " ++ show (total distinct) ++ " outcomes judged, " ++ show (length findings) ++ " faults; the longest: "
       ++ intercalate ", " [of' t ++ " on " ++ player t ++ " " ++ showFFloat (Just 0) (took t) "" ++ " s" | t <- slowest])
  -- only at night, and only with a sound runtime, does it make sense to break one
  missed <- if campaign == Push || not (null findings) then pure [] else map fst . filter (null . snd) <$> broken root out wide
  closing <- (+ 300) <$> getMonotonicTime
  report <- forM (take 3 (perPlayer findings)) $ \f -> do
    say ("looking into " ++ called f ++ " on " ++ title (who f))
    small' <- if what f < 0 then pure f else shrink closing out ps f >>= alone out
    written out f small'
  ended <- getMonotonicTime
  writeFile (out </> "results.tsv") . unlines $ "player\tkind\tscenarios\truns\toutcomes\tundecided\tseconds" :
    [ intercalate "\t" [player t, of' t, show (scenarios t), show (runs t), show (distinct t), show (undecided t), showFFloat (Just 1) (took t) ""] | t <- tallies ]
  let absent = [title p ++ " (" ++ why ++ ")" | p <- every, Just why <- [missing p]]
      byPlayer = Map.fromListWith (+) [(player t, runs t) | t <- tallies]
  unless (null findings) $ die (unlines (concat report ++ [show (length findings) ++ " outcomes or endings are not allowed; what was played is in " ++ out
                                                          , "one of them again: runghc -itests/assurance tests/assurance/Actors.hs build/replay --again FILE"]))
  unless (null missed) $ die (unlines [ "a runtime with a fault put into it passed: " ++ m | m <- missed])
  when (total undecided * 100 > total distinct) $ die ("the judge gave up on " ++ show (total undecided) ++ " of " ++ show (total distinct) ++ " outcomes, too many to say anything")
  putStrLn ("PASS " ++ intercalate ", " [t ++ " " ++ show n ++ " runs" | (t, n) <- Map.toList byPlayer] ++ "; " ++ show (total distinct) ++ " outcomes, " ++ show (total undecided) ++ " of them undecided"
            ++ (if campaign == Push then "" else "; " ++ show (length planted) ++ " planted faults caught") ++ (if null absent then "" else "; not here: " ++ intercalate ", " absent) ++ ", " ++ showFFloat (Just 0) (ended - begun) " s")
  where
    perPlayer fs = Map.elems (Map.fromListWith (\_ old -> old) [((title (who f), signature (fault f)), f) | f <- fs])
    signature f = case f of { Wrong _ _ -> 0; Lost (Behind _ _) -> 1; Lost Died {} -> 2 :: Int }

-- Each planted fault in a runtime of its own, on the corpus: what is wrong with that
-- runtime, and what its player was seen to do wrong; nothing means that it got away.
broken :: FilePath -> FilePath -> Int -> IO [(String, [String])]
broken root out wide = pool (max 1 (wide `div` 2)) [trial (k, p) | (k, p) <- zip [1 :: Int ..] planted]
  where
    trial (k, p) = do
      let folder = out </> "planted" </> show k
      plant root (folder </> "tree") p
      ready <- playersHere 60 root (folder </> "tree") folder -- the corpus takes some seconds
      case [q | q <- ready, title q `elem` ["one", by p]] of
        qs | any ((== by p) . title) qs -> do
          troubles <- mapM build qs
          forM_ troubles $ mapM_ (\why -> die ("\"" ++ defect p ++ "\" does not build\n" ++ why))
          createDirectoryIfMissing True (folder </> "cases")
          found <- attempt folder qs (if any chosen [q | q <- qs, title q == by p] then 1 else 5 :: Int)
          removePathForcibly (folder </> "tree")
          pure (defect p, [show (length fs) ++ " things not allowed in " ++ show (runs t) ++ " runs on " ++ player t ++ ", first in " ++ called f | (t, fs@(f : _)) <- found, player t == by p])
        _ -> pure (defect p ++ " (nobody plays it)", [])
      where
        -- a small machine races less: where chance has a part, more than one try
        attempt folder qs tries = do
          (first, others) <- corpus root >>= rehearse 30000 folder qs
          found <- (first ++) <$> sequence others
          if tries > 1 && null [() | (t, _ : _) <- found, player t == by p] then attempt folder qs (tries - 1) else pure found

-- One scenario again: first the very run it was found in, twice, and then others.
again :: FilePath -> [Player] -> Kept -> IO ()
again out ps k = do
  forM_ (told k) $ \(name', n, t, digest') -> forM_ [p | p <- ps, title p == name'] $ \p -> do
    twice <- forM ["a", "b"] $ \w -> play p (out </> "cases" </> "again-" ++ w) [(n, kept k)] 0 (t + 1)
    forM_ twice $ \(rows, losses) -> do
      forM_ [r | r <- rows, turn r == t] $ \r -> putStrLn ("run " ++ show t ++ " on " ++ name' ++ (if not (chosen p) then ", which chooses no schedules" else if digest r == digest' then ", the same schedule" else ", but another schedule than then: the runtime or the library has changed")
                                    ++ "\n" ++ outcome (host p) (seen r))
      mapM_ print losses
  results <- rehearse 100000 out ps [k] >>= \(first, others) -> (first ++) <$> sequence others
  forM_ results $ \(t, found) -> putStrLn (player t ++ ": " ++ show (runs t) ++ " runs, " ++ show (distinct t) ++ " outcomes, " ++ show (length found) ++ " faults") >> forM_ (take 3 found) (\f -> case fault f of
    Wrong _ saw -> putStrLn (outcome (host (who f)) saw)
    Lost l -> print l)
  when (any (not . null . snd) results) $ exitWith (ExitFailure 1)
  where
    outcome h saw = "  " ++ show (judge h 100000 (kept k) saw) ++ "\n" ++ unlines ["    actor " ++ show i ++ ": " ++ intercalate "; " said | (i, said) <- zip [0 :: Int ..] saw]
