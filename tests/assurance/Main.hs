-- Intent: run a fixed push corpus, a nightly block that no other night has, or
-- one case again; judge every target against the answers worked out in Terms;
-- and write down what ran where, what could not run and why.
module Main (main) where

import Control.Concurrent (myThreadId, throwTo)
import Control.Monad
import Data.Char (ord)
import Data.IORef
import Data.List (intercalate, nub)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isNothing)
import GHC.Clock (getMonotonicTime)
import GHC.Conc (getNumProcessors)
import Numeric (showFFloat, showHex)
import System.Directory
import System.Environment
import System.Exit
import System.FilePath
import System.IO
import System.Info (arch, os)
import System.Posix.Signals (Handler (CatchOnce), installHandler, sigTERM)
import System.Process (readProcessWithExitCode)
import Text.Read (readMaybe)
import Batch
import Faults
import Forms
import Process (pool)
import Runner
import SelfTest
import Targets
import Terms

data Campaign = Push | Nightly Int | One Int deriving (Eq, Show)

-- a program and the target it is for
data Job = Job { label :: String, target :: String, program :: Program }

-- ---- what to run -------------------------------------------------------------

-- Cases in a program, so that each form once makes four programs and the forms
-- only native has make two. Twice as many cases take four times as long to compile.
sharedSize, nativeSize :: Int
sharedSize = (length shared + 3) `div` 4
nativeSize = (length native1 + 1) `div` 2

-- programs of one night that run in Sol
nightlyBlocks :: Int
nightlyBlocks = 128

plan :: Campaign -> [Job]
plan campaign = case campaign of
  -- each form at the top of a case at least once on each host, and an eighth of
  -- those cases on every other target
  Push ->
    [Job ("shared-" ++ show i) "native" p | (i, p) <- number everyShared]
      ++ [Job ("widths-" ++ show i) "native" p | (i, p) <- number everyNative]
      ++ [Job "eighth" t (eighth k) | (k, t) <- zip [0 ..] others]
      ++ [Job "sound-twins" "native" (Sound (map sound mistakes))]
      ++ [Job ("shared-" ++ show i) "sol" p | (i, p) <- number everyShared]
      ++ [Job "sound-twins" "sol" (Sound (filter (not . onlyOnNative) (map sound mistakes)))]
      ++ refusals mistakes
    where
      everyShared = programs sharedSize [0 .. length shared - 1]
      everyNative = programs nativeSize [nativeFrom .. nativeFrom + length native1 - 1]
      mistakes = map faultFor [faultFrom .. faultFrom + length faults - 1]
      others = ["native/unfused", "x86-64", "rv64", "rv32"]
      eighth k = Sound (cases ([k, k + 8 .. length shared - 1] ++ map (nativeFrom +) [k, k + 8 .. length native1 - 1]))
  -- Broadly in Sol, which starts at once, and an eighth of that natively; each
  -- setting and each other machine has programs of its own.
  Nightly run ->
    [Job ("shared-" ++ show i) "native" p | (i, p) <- take 16 blocks]
      ++ [Job ("widths-" ++ show i) "native" p | (i, p) <- widthBlocks]
      ++ [Job ("shared-" ++ show i) ("native/" ++ t) p | ((i, p), (t, _)) <- zip (drop 16 blocks) configurations]
      ++ [Job ("widths-" ++ show i) ("native/" ++ t) p | ((i, p), (t, _)) <- zip (cycle widthBlocks) configurations]
      ++ concat [[Job ("shared-" ++ show i) t p | (i, p) <- take 4 (drop (32 + 4 * k) blocks)] ++ [Job ("widths-" ++ show i) t p | (i, p) <- take 1 (drop k widthBlocks)] | (k, t) <- zip [0 ..] ["x86-64", "rv64", "rv32"]]
      ++ [Job ("shared-" ++ show i) "sol" p | (i, p) <- blocks]
      ++ concat [ Job ("sound-twins-" ++ show k) "native" (Sound (map sound turn)) : Job ("sound-twins-" ++ show k) "sol" (Sound (filter (not . onlyOnNative) (map sound turn))) : refusals turn | (k, turn) <- number mistakes]
    where
      blocks = number (programs sharedSize [run * nightlyBlocks * sharedSize .. (run + 1) * nightlyBlocks * sharedSize - 1])
      widthBlocks = number (programs nativeSize [nativeFrom + n | n <- [run * 4 * nativeSize .. (run + 1) * 4 * nativeSize - 1]])
      mistakes = [map faultFor turn | turn <- chunks (length faults) [faultFrom + n | n <- [run * 4 * length faults .. (run + 1) * 4 * length faults - 1]]]
  One n
    | n >= faultFrom -> let w = faultFor n in
        [Job "sound" t (Sound [sound w]) | t <- hostsOf (sound w)] ++ [Job "mistaken" t (Mistaken [w] []) | t <- hostsOf (sound w)]
    | otherwise -> let c = fst (caseFor n) in [Job "case" t (Sound [c]) | t <- hostsOf c]
  where
    number :: [a] -> [(Int, a)]
    number = zip [0 ..]
    programs size ns = map (Sound . cases) (chunks size ns)
    cases = map (fst . caseFor)
    hostsOf c = "native" : ["sol" | not (onlyOnNative c)]

-- one program for each stage of checking, on both hosts
refusals :: [Wrong] -> [Job]
refusals ws = [ Job ("mistakes-" ++ show at) t (Mistaken mine (take (length mine + 1) [sound w | w <- ws, stage (fault w) /= at, able t (sound w)]))
              | at <- [minBound .. maxBound], t <- ["native", "sol"], let mine = [w | w <- ws, stage (fault w) == at, able t (sound w)], not (null mine) ]
  where able t c = t /= "sol" || not (onlyOnNative c)

-- ---- running it --------------------------------------------------------------

data Options = Options { campaign :: Campaign, only :: Maybe String, width :: Int }

options :: Int -> [String] -> Maybe Options
options wide args = case args of
  "--push" : rest -> more (Options Push Nothing wide) rest
  "--nightly" : n : rest -> number n >>= \k -> guard (k > 0 && k < nativeFrom `div` (nightlyBlocks * sharedSize)) >> more (Options (Nightly k) Nothing wide) rest
  "--case" : n : rest -> number n >>= \k -> more (Options (One k) Nothing wide) rest
  _ -> Nothing
  where
    number n = readMaybe n >>= \k -> guard (k >= 0) >> Just k
    more o rest = case rest of
      [] -> Just o
      "--on" : t : rest' -> more o { only = Just t } rest'
      "--jobs" : n : rest' -> number n >>= \k -> guard (k > 0) >> more o { width = k } rest'
      _ -> Nothing

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  -- the cases' texts are bytes already
  mapM_ (`hSetEncoding` char8) [stdout, stderr]
  me <- myThreadId
  _ <- installHandler sigTERM (CatchOnce (throwTo me (ExitFailure 143))) Nothing
  args <- getArgs
  -- a compiler for a program of this size takes about a gigabyte
  wide <- min 4 <$> getNumProcessors
  (out, opts) <- case args of
    path : rest | Just o <- options wide rest -> (\p -> (p, o)) <$> makeAbsolute path
    _ -> die "usage: Main.hs OUT (--push | --nightly RUN | --case N) [--on TARGET] [--jobs N]"
  root <- getCurrentDirectory
  createDirectoryIfMissing True out
  entries <- listDirectory out
  unless (null entries) $ die ("choose an empty output directory: " ++ out)
  begun <- getMonotonicTime
  selfTest (out </> "self-test")
  targets <- targetsHere root out
  let byTitle = Map.fromList [(title t, t) | t <- targets]
      retarget j = case (only opts, campaign opts) of
        (Just t, One _) -> [j { target = t } | target j == "native"]
        (Just t, _) -> [j | target j == t]
        _ -> [j]
      wanted = concatMap retarget (plan (campaign opts))
      here = [(j, t) | j <- wanted, Just t <- [Map.lookup (target j) byTitle], isNothing (missing t)]
  forM_ (only opts) $ \t -> case Map.lookup t byTitle of
    Nothing -> die ("no target " ++ t ++ "; there are " ++ intercalate ", " (Map.keys byTitle))
    Just found -> forM_ (missing found) (\why -> die (t ++ " cannot run here: " ++ why))
  when (null here) $ die "nothing to run"
  trials <- newIORef 0
  -- when there is something to look into, ten minutes are for that
  let lab = Lab (width opts) out trials 0
      total = length here
  finished <- newIORef (0 :: Int)
  results <- pool (width opts) [ do
      from <- getMonotonicTime
      verdict <- attempt t (out </> "cases" </> folderOf j) (program j)
      to <- getMonotonicTime
      k <- atomicModifyIORef' finished (\n -> (n + 1, n + 1))
      putStrLn (show k ++ "/" ++ show total ++ " " ++ maybe "ok  " (const "FAIL") verdict ++ " " ++ target j ++ " " ++ label j ++ ", "
                ++ show (length (members (program j))) ++ " cases, " ++ seconds' (to - from) ++ maybe "" (\(why, ns) -> ": " ++ show why ++ " " ++ show (take 8 ns)) verdict)
      pure (j, t, verdict, to - from)
    | (j, t) <- here ]
  now <- getMonotonicTime
  report <- fmap concat $ forM (take 3 [r | r@(_, _, Just _, _) <- results]) $ \(j, t, verdict, _) -> do
    let (why, named) = fromMaybe (Different, []) verdict
    putStrLn ("looking into " ++ target j ++ " " ++ label j)
    investigate lab { closing = now + 600 } t why named (program j)
  ended <- getMonotonicTime
  evidence out root opts targets wanted [(j, v, s) | (j, _, v, s) <- results] (ended - begun)
  let failed = length [() | (_, _, Just _, _) <- results]
      count' = length (nub [ident c | (j, _, _, _) <- results, Sound cs <- [program j], c <- cs])
      planted = length (nub [ident (sound w) | (j, _, _, _) <- results, Mistaken ws _ <- [program j], w <- ws])
      ran = nub [target j | (j, _, _, _) <- results]
      absent = [title t ++ " (" ++ why ++ ")" | t <- targets, Just why <- [missing t]]
  unless (failed == 0) $ die (unlines (report ++ [show failed ++ " of " ++ show total ++ " programs failed; what each did is in " ++ (out </> "cases")
                                                  , "one case again: runghc -itests/assurance tests/assurance/Main.hs build/replay --case N --on TARGET"]))
  putStrLn ("PASS " ++ show count' ++ " sound cases and " ++ show planted ++ " mistakes on " ++ unwords ran
            ++ (if null absent then "" else "; not run: " ++ intercalate ", " absent) ++ ", " ++ seconds' (ended - begun))

folderOf :: Job -> FilePath
folderOf j = label j ++ "@" ++ map (\c -> if c == '/' then '-' else c) (target j)

seconds' :: Double -> String
seconds' s = showFFloat (Just 1) s " s"

-- ---- what is written down ----------------------------------------------------

evidence :: FilePath -> FilePath -> Options -> [Target] -> [Job] -> [(Job, Maybe (Failure, [Int]), Double)] -> Double -> IO ()
evidence out root opts targets wanted results took = do
  (_, revision, _) <- readProcessWithExitCode "git" ["-C", root, "rev-parse", "HEAD"] ""
  (_, changes, _) <- readProcessWithExitCode "git" ["-C", root, "status", "--porcelain"] ""
  (_, compiler, _) <- readProcessWithExitCode (root </> "fpr") ["--version"] ""
  createDirectoryIfMissing True (out </> "cases")
  writeFile (out </> "campaign.json") $ object
    [ ("generator", "3"), ("campaign", string (show (campaign opts))), ("revision", string (concat (take 1 (lines revision)))), ("changed", if null changes then "false" else "true")
    , ("compiler", string (concat (take 1 (lines compiler)))), ("host", string (arch ++ "-" ++ os)), ("seconds", showFFloat (Just 1) took "")
    , ("soundCases", show (length soundOnes)), ("mistakes", show (length planted))
    , ("madeAgain", show (sum [snd (caseFor n) | n <- soundOnes, n < faultFrom]))
    , ("targets", "[" ++ intercalate ",\n  " (map described targets) ++ "]") ] ++ "\n"
  writeFile (out </> "results.tsv") . unlines $ "case\tform\ttarget\tresult" : nub
    ([ intercalate "\t" [show (ident c), formOf c, target j, resultFor (ident c) verdict] | (j, verdict, _) <- results, c <- toldOf (program j) ]
      ++ [ intercalate "\t" [show (ident c), formOf c, "sol", "unsupported: a form only native has"] | not solOff, (Job _ "native" (Sound cs), _, _) <- results, c <- cs, onlyOnNative c ])
  writeFile (out </> "cases" </> "coverage.tsv") . unlines $ intercalate "\t" ("form" : "family" : ran) :
    [ intercalate "\t" (name r : family r : [show (Map.findWithDefault 0 (t, name r) uses) | t <- ran]) | r <- rows ++ map right faults ]
  writeFile (out </> "cases" </> "pairs.tsv") . unlines $ "around\tinside\tcases" :
    [ intercalate "\t" [p, q, show n] | ((p, q), n) <- Map.toList pairs ]
  where
    ran = nub [target j | (j, _, _) <- results]
    solOff = "sol" `notElem` ran
    soundCases = Map.elems (Map.fromList [(ident c, c) | (j, _, _) <- results, Sound cs <- [program j], c <- cs])
    soundOnes = map ident soundCases
    planted = nub [ident (sound w) | (j, _, _) <- results, Mistaken ws _ <- [program j], w <- ws]
    toldOf p = case p of { Sound cs -> cs; Mistaken ws _ -> map broken ws }
    formOf c
      | n >= faultFrom = "mistake " ++ name (right (turning faults))
      | n >= nativeFrom = name (turning native1)
      | otherwise = name (turning shared)
      where n = ident c
            turning xs = xs !! ((if n >= faultFrom then n - faultFrom else n) `mod` length xs)
    resultFor n verdict = case verdict of
      Nothing -> "pass"
      Just (why, ns) | null ns || n `elem` ns -> "FAIL " ++ show why
                     | otherwise -> "in a program that failed"
    uses = Map.fromListWith (+) [ ((target j, f), 1 :: Int) | (j, Nothing, _) <- results, Sound cs <- [program j], c <- cs, f <- features (body c) ]
    pairs = Map.fromListWith (+) [ (p, 1 :: Int) | c <- soundCases, p <- nub (nested (body c)) ]
    described t = object ([("name", string (title t))] ++ case missing t of
      Just why -> [("state", string "unavailable"), ("reason", string why)]
      Nothing -> case [(v, s, length (toldOf (program j))) | (j, v, s) <- results, target j == title t] of
        [] | title t `elem` map target wanted -> [("state", string "not run")]
           | otherwise -> [("state", string "not in this campaign")]
        these -> [ ("state", string "ran"), ("programs", show (length these)), ("cases", show (sum [n | (_, _, n) <- these]))
                 , ("failed", show (length [() | (Just _, _, _) <- these])), ("seconds", showFFloat (Just 1) (sum [s | (_, s, _) <- these]) "") ])

-- each family with those directly inside it
nested :: Expr -> [(String, String)]
nested e = case e of
  App r _ _ args -> [(family r, family q) | a <- args, App q _ _ _ <- [under a]] ++ concatMap (nested . under) args
  Perform _ a -> nested a
  _ -> []
  where under a = case a of { E b -> b; F _ b -> b; _ -> Lit TInt (N 0) }

object :: [(String, String)] -> String
object fields = "{" ++ intercalate ", " [string k ++ ": " ++ v | (k, v) <- fields] ++ "}"

string :: String -> String
string s = "\"" ++ concatMap escaped s ++ "\""
  where escaped c | c `elem` "\"\\" = ['\\', c]
                  | c < ' ' || c > '~' = let h = showHex (ord c) "" in "\\u" ++ replicate (4 - length h) '0' ++ h
                  | otherwise = [c]
