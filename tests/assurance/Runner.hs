-- Intent: what counts as a failure, and what is done with one. A failing
-- program is cut down to the cases that fail, each case to the smallest term
-- that still fails in the same way, and that becomes a test of its own. A
-- failure that does not come again stays a failure but makes no test.
module Runner where

import Control.Exception (finally)
import Control.Monad
import qualified Data.ByteString.Char8 as B
import Data.Char (isAlpha, isDigit)
import Data.IORef
import Data.List (isPrefixOf, minimumBy, nub, sortOn)
import Data.Maybe (fromMaybe, isJust)
import Data.Ord (comparing)
import qualified Data.Set as Set
import GHC.Clock (getMonotonicTime)
import System.Directory
import System.FilePath
import Batch
import Faults
import Process
import Targets
import Terms

-- sound cases; or mistakes of one stage, standing among sound cases
data Program = Sound [Case] | Mistaken [Wrong] [Case]

members :: Program -> [Case]
members (Sound cs) = cs
members (Mistaken ws cs) = weave (map broken ws) cs
  where weave (p : ps) (q : qs) = p : q : weave ps qs
        weave ps qs = ps ++ qs

data Failure
  = Different               -- it ran and printed something else
  | Rejected String         -- a sound program was refused, in these words
  | Stopped String Ending   -- a phase neither answered nor refused
  | Accepted                -- a program with a mistake in it went through
  | Misdirected             -- it was refused, but not for each mistake and only for them
  deriving (Eq, Show)

-- the failure, and the numbers of the cases it can be laid to
judge :: Program -> Outcome -> Maybe (Failure, [Int])
judge program outcome' = case (program, outcome') of
  -- perhaps the first case whose line is missing, or one soon after it when the
  -- last lines were lost with the program
  (Sound cs, Broke what how got) | what == "run" ->
    let seen = Set.fromList got in Just (Stopped what how, take 3 (nub (map fst (dropWhile ((`Set.member` seen) . snd) (inOrder cs)))))
  (_, Broke what how _) -> Just (Stopped what how, [])
  (Sound cs, Printed got)
    | got == expected cs -> Nothing
    | otherwise -> let seen = Set.fromList got in Just (Different, [ident c | c <- cs, any ((`Set.notMember` seen) . line c) inputs])
  (Sound cs, Refused why) -> Just (Rejected (gist (head' why)), nub [n | (Just n, _) <- blamed (source cs) why])
  (Mistaken _ _, Printed _) -> Just (Accepted, [])
  (Mistaken ws _, Refused why) -> case told ws (source (members program)) why of
    [] -> Nothing
    wrong -> Just (Misdirected, nub [n | (Just n, _) <- wrong])
  where head' = concat . take 1

-- a message without its place, its numbers and what follows its first words, so
-- that a smaller program can be refused in the same way
gist :: String -> String
gist m = unwords (take 4 (filter (any isAlpha) (words (filter (not . isDigit) (if "in " `isPrefixOf` said then fromMaybe said (after ": " said) else said)))))
  where said = dropWhile (`elem` ": 0123456789") (fromMaybe m (after ".fpr:" m))

-- One program on one target, in a folder of its own. What is big is removed;
-- the program, its answers and what each phase printed stay.
attempt :: Target -> FilePath -> Program -> IO (Maybe (Failure, [Int]))
attempt target dir program = do
  createDirectoryIfMissing True dir
  let cs = members program
      src = dir </> "case.fpr"
      at = dir </> "case"
  B.writeFile src (B.pack (unlines (map snd (source cs))))
  outcome' <- (case program of
      Sound _ -> B.writeFile (dir </> "case.expected") (B.pack (unlines (expected cs))) >> answers target (30 + 2 * fromIntegral (length cs)) src at
      Mistaken ws _ -> do
        B.writeFile (dir </> "case.refused") (B.pack (unlines [show (ident (sound w)) ++ " " ++ reason (fault w) | w <- ws]))
        compiles target src at)
    `finally` mapM_ (removePathForcibly . (at ++)) [".native-test", ".image"]
  let verdict = judge program outcome'
  when (isJust verdict) $ B.writeFile (dir </> "outcome.txt") (B.pack (show verdict ++ "\n" ++ differences program outcome'))
  pure verdict

-- what to look at first
differences :: Program -> Outcome -> String
differences program outcome' = unlines $ case (program, outcome') of
  (Sound cs, Printed got) -> let want = expected cs in
    ["- " ++ l | l <- want, l `Set.notMember` Set.fromList got] ++ ["+ " ++ l | l <- got, l `Set.notMember` Set.fromList want] ++ ["the order or the number of lines differs" | Set.fromList got == Set.fromList want]
  (Mistaken ws _, Refused why) -> [maybe "?" show n ++ " " ++ m | (n, m) <- told ws (source (members program)) why]
  (_, Printed _) -> ["accepted"]
  (_, Refused why) -> why
  (_, Broke what how text) -> (what ++ " " ++ show how) : reverse (take 8 (reverse text))

-- ---- smaller failures --------------------------------------------------------

-- `closing`: when to stop looking for something smaller, by the monotonic clock
data Lab = Lab { jobs :: Int, folder :: FilePath, count :: IORef Int, closing :: Double }

-- does it fail like this? After closing time nothing new does.
again :: Lab -> Target -> Failure -> Program -> IO Bool
again lab target why program = do
  now <- getMonotonicTime
  if now > closing lab then pure False else trial lab target why program

trial :: Lab -> Target -> Failure -> Program -> IO Bool
trial lab target why program = do
  n <- atomicModifyIORef' (count lab) (\k -> (k + 1, k))
  got <- attempt target (folder lab </> "trials" </> show n) program
  pure (fmap fst got == Just why)

-- The sets of cases to look into. First each case the failure names, by itself;
-- if none of them fails alone, what is left of the program when every part has
-- gone that it fails without.
isolate :: Lab -> Target -> Failure -> [Int] -> [Case] -> IO [[Case]]
isolate lab target why named cs = do
  let suspects = take 4 [[c] | c <- cs, ident c `elem` named]
  alone <- pool (jobs lab) (map (again lab target why . Sound) suspects)
  case [s | (s, True) <- zip suspects alone] of
    [] -> (: []) <$> without (24 :: Int) 2 cs
    found -> pure found
  where
    without budget n set
      | budget <= 0 || length set < 2 = pure set
      | otherwise = do
          let size = max 1 ((length set + n - 1) `div` n)
              parts' = chunks size set
              rests = [concat (take i parts' ++ drop (i + 1) parts') | n > 2, i <- [0 .. length parts' - 1]]
              tries = take budget (parts' ++ rests)
          hits <- firstHit tries
          case hits of
            Just smallerSet -> without (budget - length tries) 2 smallerSet
            Nothing | size == 1 -> pure set
                    | otherwise -> without (budget - length tries) (2 * n) set
    firstHit [] = pure Nothing
    firstHit sets = do
      let (now, later) = splitAt (jobs lab) sets
      got <- pool (jobs lab) (map (again lab target why . Sound) now)
      case [s | (s, True) <- zip now got] of
        s : _ -> pure (Just s)
        [] -> firstHit later

chunks :: Int -> [a] -> [[a]]
chunks _ [] = []
chunks n xs = take n xs : chunks n (drop n xs)

-- Smaller and smaller for as long as it fails in the same way. What takes away
-- about half is tried first, and the budget bounds the trials on a slow target.
reduce :: Int -> Int -> (a -> Expr) -> (a -> [a]) -> (a -> IO Bool) -> a -> IO a
reduce width budget0 view candidates fails start = go budget0 (Set.singleton (key start)) start
  where
    key = fst . render . view
    size = weight . view
    go budget seen best = try budget seen best (sortOn (\c -> abs (2 * size c - size best)) (filter ((< size best) . size) (candidates best)))
    try budget seen best cs = case unseen seen cs of
      [] -> pure best
      _ | budget <= 0 -> pure best
      fresh -> do
        let now = take (min width budget) fresh
            seen' = foldr (Set.insert . key) seen now
        hits <- pool width (map fails now)
        case [c | (c, True) <- zip now hits] of
          [] -> try (budget - length now) seen' best (drop (length now) fresh)
          found -> go (budget - length now) seen' (minimumBy (comparing size) found)
    unseen seen cs = case cs of
      [] -> []
      c : rest | key c `Set.member` seen -> unseen seen rest
               | otherwise -> c : unseen (Set.insert (key c) seen) rest

-- ---- from a failure to a test ------------------------------------------------

-- Find what fails in a program, make it small, make sure it comes again, and
-- write it down as a test. The answer is what to tell. A target that cannot do a
-- program with no cases in it is broken itself, and says nothing about them.
investigate :: Lab -> Target -> Failure -> [Int] -> Program -> IO [String]
investigate lab target why named program = do
  let empty = folder lab </> "trials" </> ("empty-" ++ map (\k -> if k == '/' then '-' else k) (title target))
  idle <- attempt target empty (Sound [])
  case (idle, program) of
    (Just (broke, _), _) -> pure [title target ++ " fails on a program with no cases in it (" ++ show broke ++ "), so this is not about them: see " ++ empty]
    (_, Sound cs) -> isolate lab target why named cs >>= mapM shrunk . take 3
    (_, Mistaken ws _) -> do
      let suspects = take 3 (if null named then ws else [w | w <- ws, ident (sound w) `elem` named])
      alone <- pool (jobs lab) [again lab target why (Mistaken [w] []) | w <- suspects]
      case [w | (w, True) <- zip suspects alone] of
        [] -> pure ["none of the mistakes fails alone, see " ++ folder lab]
        found -> mapM shrunkMistake (take 2 found)
  where
    shrunk [c] = do
      small <- reduce (jobs lab) 60 body (\k -> [k { body = e } | e <- smaller (top (onlyOnNative k)) (body k), answered e]) (again lab target why . Sound . pure) c
      keep (Sound [small]) (ident c) (fst (render (body small)))
    shrunk set = keep (Sound set) (ident (minimumBy (comparing ident) set)) (show (length set) ++ " cases that fail only together")
    shrunkMistake w = do
      small <- reduce (jobs lab) 60 (body . sound)
        (\v -> [v' | e <- smaller (top (onlyOnNative (sound v))) (body (sound v)), let v' = v { sound = (sound v) { body = e } }, stillWrong v'])
        (\v -> again lab target why (Mistaken [v] [])) w
      keep (Mistaken [small] []) (ident (sound w)) (fst (render (body (broken small))))
    keep small n what = do
      sure <- and <$> replicateM 2 (trial lab target why small)
      let stem = folder lab </> "regressions" </> "generated-v3-" ++ show n ++ "-" ++ map (\k -> if k == '/' then '-' else k) (title target)
          header = "# clause: found by the generated suite (tests/assurance), case " ++ show n ++ " on " ++ title target
          text = unlines (header : map snd (source (members small)))
      if not sure then pure ("case " ++ show n ++ " on " ++ title target ++ " " ++ show why ++ ", but not every time: " ++ what) else do
        createDirectoryIfMissing True (takeDirectory stem)
        B.writeFile (stem <.> "fpr") (B.pack text)
        case small of
          Sound cs -> B.writeFile (stem <.> "expected") (B.pack (unlines (expected cs)))
          Mistaken vs _ -> B.writeFile (stem <.> "refused") (B.pack (concatMap (reason . fault) (take 1 vs)))
        pure ("case " ++ show n ++ " on " ++ title target ++ " " ++ show why ++ ": " ++ what ++ "\n  kept as " ++ stem <.> "fpr")
