-- Intent: run a fixed push corpus or disjoint nightly seed blocks. A replay
-- uses the same generator and checks as CI, including automatic reduction.
module Main where

import Control.Monad
import Data.List (intercalate)
import Programs
import Runner
import SelfTest
import System.Directory
import System.Environment
import System.Exit
import System.FilePath
import System.IO
import System.Info (arch, os)
import Text.Read (readMaybe)

campaign :: [String] -> Maybe (Int,Int)
campaign ["--push"] = Just (0,16)
campaign ["--nightly",run] = do
  n <- readMaybe run
  guard (n > 0 && n <= (maxBound - 255) `div` 256)
  pure (n*256,256)
campaign ["--seed",value] = do
  n <- readMaybe value
  guard (n >= 0)
  pure (n,1)
campaign _ = Nothing

runCase :: FilePath -> FilePath -> Int -> IO ()
runCase root out seed = do
  let expr = generate seed
      mutant = mutation seed
      dir = out </> "cases" </> show seed
      manifest = out </> "results.tsv"
      row = intercalate "\t" [show seed,unwords (map show (features expr) ++ ["Linear","Fusion"] ++ ["Collision" | withMap seed]),show mutant]
      record status = appendFile manifest (row ++ "\t" ++ status ++ "\n")
      replay = "runghc -itests/assurance tests/assurance/Main.hs build/replay-" ++ show seed ++ " --seed " ++ show seed
  createDirectoryIfMissing True dir
  writeFile (dir </> "replay.txt") (replay ++ "\n")
  forM_ [Valid,mutant] $ \variant -> do
    let stem = dir </> show variant
    forM_ (if variant == Valid then [Native,Unfused,Sol] else [Native,Sol]) $ \backend -> do
      result <- check root stem backend variant expr
      forM_ result $ \failure -> do
        let name = intercalate "-" ["generated-v2",show seed,show variant,show backend]
            trial kind = check root (dir </> ("trial-" ++ show kind)) backend kind
        record ("FAIL " ++ show backend ++ " " ++ show variant ++ " " ++ show failure)
        putStrLn ("FAIL " ++ name ++ " " ++ show failure ++ "\n" ++ replay)
        best <- regression out name trial variant failure expr
        die ("Saved tests/conformance fixture in " ++ (out </> "regressions") ++
             " (" ++ show (length (render expr)) ++ " -> " ++ show (length (render best)) ++ " expression characters)")
  record "PASS"

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  (out,start,count) <- case args of
    path:flags | Just (first,n) <- campaign flags -> do
      absolute <- makeAbsolute path
      pure (absolute,first,n)
    _ -> die "usage: Main.hs OUT (--push | --nightly RUN_NUMBER | --seed N)"
  root <- getCurrentDirectory
  createDirectoryIfMissing True out
  entries <- listDirectory out
  unless (null entries) $ die ("choose an empty output directory: " ++ out)
  setEnv "FPR_HOME" root
  setEnv "FPR_PATH" root
  setEnv "XDG_CACHE_HOME" (out </> "cache")
  setEnv "SOL_STATE_DIR" (out </> "state")
  unless (campaign ["--push"] == Just (0,16) &&
          campaign ["--nightly","1"] == Just (256,256) &&
          campaign ["--nightly","2"] == Just (512,256) &&
          campaign ["--nightly","0"] == Nothing) $
    die "invalid fixed or rotating seed ranges"
  selfTest (out </> "self-test")
  let lastSeed = start + (count-1)
  putStrLn ("Semantic properties v2, seeds " ++ show start ++ ".." ++ show lastSeed ++ " in " ++ out)
  writeFile (out </> "campaign.json") $ concat
    ["{\"generator\":2,\"host\":",show (arch ++ "-" ++ os),
     ",\"firstSeed\":",show start,",\"count\":",show count,
     ",\"backends\":[\"native\",\"unfused\",\"sol\"],\"inputs\":[-3,0,1,5]}\n"]
  writeFile (out </> "results.tsv") "seed\tfeatures\tmutation\tresult\n"
  forM_ [start..lastSeed] (runCase root out)
  putStrLn ("PASS on default native, unfused native and Sol, programs=" ++ show count ++ ", mutations=" ++ show count)
