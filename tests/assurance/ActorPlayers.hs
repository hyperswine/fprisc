-- Intent: the hosts that act out actor scenarios (actors/play.fpr), behind one
-- question: what was seen in each run, and what went wrong that nobody could say. A
-- player that dies takes only the scenario it was in with it; the ones after that are
-- played by a new one. A host that cannot play here says why.
module ActorPlayers (Player (..), Run (..), Loss (..), playersHere, play, home) where

import Data.List (isInfixOf, isPrefixOf, isSuffixOf)
import System.Directory
import System.Environment (lookupEnv)
import System.FilePath
import Text.Read (readMaybe)
import ActorModel (Host (..), Scenario)
import ActorScenarios
import Process

data Player = Player
  { title :: String
  , host :: Host
  , chosen :: Bool          -- it has a clock and schedules of its own: the same run number
                            -- gives the same run, and waiting for nothing takes no time
  , missing :: Maybe String -- why it cannot play here
  , build :: IO (Maybe String)  -- what went wrong
  , perform :: FilePath -> [(Int, Scenario)] -> Int -> Int -> IO (Ending, String, String)
  }

-- one run of a scenario: a digest of its schedule, and what each actor said
data Run = Run { number :: Int, turn :: Int, digest :: Int, seen :: [[String]] } deriving (Eq, Show)
-- actors that a scenario left behind; or the run in which the player ended, how, and its
-- last words (no run: after the last one)
data Loss = Behind Int Int | Died (Maybe (Int, Int)) Ending String deriving (Eq, Show)

home :: FilePath
home = "tests/assurance/actors"

-- From a tree with a library and a runtime (usually this one), into a folder. A player
-- that goes on for so many seconds hangs: no run of it comes to its own end any more.
playersHere :: Double -> FilePath -> FilePath -> FilePath -> IO [Player]
playersHere atMost root tree out = do
  createDirectoryIfMissing True (out </> "bin")
  linked <- doesPathExist sol
  if linked then pure () else createFileLink fpr sol
  ci <- maybe False (not . null) <$> lookupEnv "CI"
  boards <- mapM (board ci) [("32", 1), ("64", 1), ("32", 2), ("64", 2)]
  pure $
    [ native "one" (Host False True) (["--harts", "1"] ++ concat [["--cflag", f] | f <- everything])
    -- schedules chosen too, as far as four harts that race each other allow
    , native "shaken" (Host True True) ["--harts", "4", "--cflag", "-DFPR_SCHED_PROBE"]
    , native "plain" (Host True True) ["--harts", "4"]
    , Player "sol" (Host False False) False Nothing (pure Nothing) (\at cases from runs ->
        withInput at cases (\file -> step atMost (at ++ "-sol") fpr ["sol", root </> home </> "sol.sol", file, show from, show runs, show (patience "sol")])) ]
    ++ boards
  where
    fpr = root </> "fpr"
    sol = out </> "bin" </> "sol"
    schedule = root </> home </> "schedule.c"
    -- for one hart whose schedule is chosen: nobody is queued to run before that choice,
    -- and the runtime looks for a deadlock once an hour
    everything = ["-DFPR_SCHED_PROBE", "-DRQ_CAP=1", "-DDETECT_TICKS=36000000000"]
    -- How long a run may take, in ms of the player's own clock. A chosen one may put a
    -- tenth of a second between any two things that happen: a hundred hours. The others
    -- wait half a minute, on a clock that goes twenty times as fast or on the real one: a
    -- busy machine may stop them all for some seconds.
    patience name = if name `elem` ["one", "rv32", "rv64"] then 360000000 else if name == "shaken" || "rv" `isPrefixOf` name then 600000 else 30000 :: Int
    step limit at cmd args = call (Call cmd args own limit at)
      where own = [ ("FPR_HOME", tree), ("FPR_PATH", (root </> home) ++ ":" ++ tree), ("SOL_STATE_DIR", out </> "state"), ("XDG_CACHE_HOME", out </> "cache")
                  , ("GHCRTS", "-M3g"), ("FPR_STDOUT_LINES", "1") ]
    withInput at cases use = do
      writeFile (at ++ ".input") (unlines [show n ++ " " ++ wire s | (n, s) <- cases])
      use (at ++ ".input")

    native name h flags = Player name h (name == "one") Nothing
      (failed <$> step 900 (exe ++ "-build") fpr (["build", root </> home </> "native.fpr"] ++ flags ++ ["--with", schedule, "-o", exe]))
      (\at cases from runs -> withInput at cases (\file -> step atMost (at ++ "-" ++ name) exe [file, show from, show runs, show (patience name)]))
      where exe = out </> "bin" </> name
    failed (e, o, r) = case e of
      Exited 0 -> Nothing
      _ -> Just (show e ++ "\n" ++ unlines (take 30 (lines (r ++ o))))

    -- An image has its scenarios in the program, for a board has no files. With one hart
    -- everything is chosen as in `one`.
    board ci (bits, harts) = do
      tools <- mapM findExecutable needed
      let lacking = [t | (t, Nothing) <- zip needed tools]
      if ci && not (null lacking) then fail ("CI has no " ++ unwords lacking) else
        pure (Player name (Host (harts > 1) True) (harts == (1 :: Int)) (if null lacking then Nothing else Just ("no " ++ unwords lacking)) (pure Nothing) perform')
      where
        name = "rv" ++ bits ++ (if harts == 1 then "" else "x" ++ show harts)
        needed = ["riscv64-unknown-elf-gcc", "qemu-system-riscv" ++ bits]
        perform' at cases from runs = do
          let source = at ++ "-" ++ name ++ ".fpr"
              image = at ++ "-" ++ name ++ ".image"
              flags = unwords (if harts == 1 then everything else take 1 everything)
          writeFile source (embedded cases from runs (patience name))
          made <- step 900 (at ++ "-" ++ name ++ "-build") "make"
            [ "-s", "-C", tree, "-o", "fpr", "bare-metal", "XLEN=" ++ bits, "FPRC=" ++ fpr, "SOL=" ++ sol, "HARTS=" ++ show harts, "PROG=" ++ source
            , "BUILD=" ++ image, "IMAGE=" ++ image </> "image.elf", "EXTRA_RT=" ++ schedule, "FPR_LAYOUT_CFLAGS=" ++ flags ]
          result <- case failed made of
            Just why -> pure (Unstarted why, "", "")
            Nothing -> do
              (e, o, r) <- step atMost (at ++ "-" ++ name) ("qemu-system-riscv" ++ bits)
                [ "-accel", "tcg,thread=" ++ (if harts == 1 then "single" else "multi"), "-machine", "virt", "-smp", show harts, "-m", "256M", "-nographic", "-bios", "none"
                , "-kernel", image </> "image.elf" ]
              -- a board's last word says that it ended well; its lines end as a terminal wants them
              let text = filter (/= '\r') o
                  over = any ("[fpr] main =>" `isPrefixOf`) (lines text)
              pure (if e == Exited 0 && not over then Exited 1 else e, text, r)
          removePathForcibly image
          pure result

-- a program that has its input in it
embedded :: [(Int, Scenario)] -> Int -> Int -> Int -> String
embedded cases from runs patience = unlines
  [ "# Intent: actor scenarios for a host without files.", "unsafe program.", "Chosen = use \"chosen\"."
  , "main = Chosen.plays " ++ unwords [show patience, "\"" ++ concat [concatMap quoted (show n ++ " " ++ wire s) ++ "\\n" | (n, s) <- cases] ++ "\"", show from, show runs] ++ "." ]
  where quoted c = case c of { '"' -> "\\\""; '\\' -> "\\\\"; '{' -> "\\{"; _ -> [c] }

-- Every scenario so many times, from that run on. `at` names the files it leaves. A
-- player that ends early is started again for what is left, but not one that hung.
play :: Player -> FilePath -> [(Int, Scenario)] -> Int -> Int -> IO ([Run], [Loss])
play player at cases from runs = go (3 :: Int) (0 :: Int) cases
  where
    go _ _ [] = pure ([], [])
    go lives k todo = do
      (ending, out, err) <- perform player (at ++ (if k == 0 then "" else "-" ++ show k)) todo from runs
      let (rows, behind) = parsed out
          words' = lastWords (err ++ (if any ("[ERR]" `isInfixOf`) (lines err) then "" else out))
          past = [n | (n, _) <- todo, n `elem` map number (take 1 (reverse rows))]
          rest = case past of
            [] -> todo
            n : _ | turn (last rows) == from + runs - 1 -> drop 1 (dropWhile ((/= n) . fst) todo)
                  | otherwise -> dropWhile ((/= n) . fst) todo
          here = case (rest, rows) of
            ([], _) -> Nothing
            ((n, _) : _, _ : _) | number (last rows) == n -> Just (n, turn (last rows) + 1)
            ((n, _) : _, _) -> Just (n, from)
      if ending == Exited 0 then pure (rows, behind) else do
        (rows', losses) <- if lives <= 1 || ending == Late then pure ([], []) else go (lives - 1) (k + 1) (drop 1 rest)
        pure (rows ++ rows', behind ++ [Died here ending words'] ++ losses)
    -- the runtime says why it stops in lines of its own; an actor that fails has one too,
    -- as the scenarios want it
    lastWords text = unwords (reverse (take 3 [l | l <- reverse (lines text), not (null l), not ("actor failed" `isInfixOf` l)]))

parsed :: String -> ([Run], [Loss])
parsed text = ([Run n t d (map (split ';') (split '|' o)) | (n, t, d, o) <- rows, not (leaves o)], [Behind n k | (n, _, _, o) <- rows, leaves o, Just k <- [readMaybe (drop (length left) o)]])
  where
    left = "left behind: "
    leaves o = left `isPrefixOf` o
    whole = if "\n" `isSuffixOf` text then lines text else take (length (lines text) - 1) (lines text)
    rows = [ (n, t, d, drop 1 o) | l <- whole, (a, b) <- [cut l], (c, e) <- [cut (drop 1 b)], (f, o) <- [cut (drop 1 e)]
           , Just n <- [readMaybe a], Just t <- [readMaybe c], Just d <- [readMaybe f] ]
    cut = break (== ' ')

split :: Char -> String -> [String]
split c s = case break (== c) s of { (a, _ : b) -> a : split c b; (a, []) -> [a] }
