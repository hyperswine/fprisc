module Main where

import qualified BuildCache as Cache
import Control.Concurrent (threadDelay)
import Control.Exception (bracket, try)
import Control.Monad (unless, forM_)
import qualified Data.ByteString as B
import System.Directory
import System.Environment
import System.Exit
import System.FilePath
import qualified System.Posix.Files as F
import System.Posix.Temp (mkdtemp)
import Data.Time.Clock
import System.Process
import System.IO (hFlush, hGetLine, stdout)

expect msg b = unless b (fail msg)
same a b = (==) <$> (F.fileID <$> F.getFileStatus a) <*> (F.fileID <$> F.getFileStatus b)
exists p = doesFileExist p >>= expect ("missing " ++ p)
absent p = doesPathExist p >>= expect ("unexpected " ++ p) . not

main = do
  args <- getArgs
  if args == ["gc"] then putStrLn "ready" >> hFlush stdout >> Cache.command ["gc","--max-mib=0"] else do
    tmp <- getTemporaryDirectory
    bracket (mkdtemp (tmp </> "artifact-cache.XXXXXX")) removePathForcibly $ \base -> do
      setEnv "XDG_CACHE_HOME" base
      unsetEnv "FPR_CACHE_MAX_MIB"
      dir <- getXdgDirectory XdgCache "fpr"
      expect "isolated cache" (normalise dir == normalise (base </> "fpr"))
      withCurrentDirectory base (test dir)

test dir = do
  let units = dir </> "build/units"
      a = units </> "u-123456789abc-ccore4-aa.s"
      b = units </> "u-123456789abc-ccore4-bb.s"
      obj = dir </> "unit-obj/mac" </> replicate 64 'a' <.> "o"
      runs = dir </> "run"
      recent = runs </> "recent-123"
      old = runs </> "old-abc"
      keep = units </> "notes.s"
      sym = units </> "u-123456789abc-ccore4-cc.s"
      helper k = "build/test-helpers/frames" </> replicate 64 k </> "emit"
      gc = Cache.command ["gc","--max-mib=0"]
  forM_ [units,takeDirectory obj,runs,takeDirectory (helper '1'),takeDirectory (helper '2')] (createDirectoryIfMissing True)
  forM_ [a,b,keep,helper '1',helper '2'] (\p -> writeFile p "same")
  F.createSymbolicLink keep sym
  writeFile obj "object"
  Cache.command ["compact"]
  Cache.command ["compact"]
  same a b >>= expect "duplicate keys share bytes"
  same a obj >>= expect "different bytes isolated" . not
  same (helper '1') (helper '2') >>= expect "helpers opt-in" . not
  Cache.command ["compact","--test-helpers"]
  same (helper '1') (helper '2') >>= expect "legacy helpers shared"
  Cache.command ["doctor"]
  Cache.command ["gc","--dry-run","--max-mib=0"]
  mapM_ exists [a,b,obj,keep]
  -- A collector cannot take the exclusive lock while another process builds.
  exe <- getExecutablePath
  child <- Cache.withCache $ do
    (_,Just output,_,procHandle) <- createProcess (proc exe ["gc"]) { std_out = CreatePipe }
    hGetLine output >>= expect "collector started" . (== "ready")
    threadDelay 100000
    getProcessExitCode procHandle >>= expect "collector blocked by reader" . (== Nothing)
    exists a
    pure procHandle
  waitForProcess child >>= expect "collector" . (== ExitSuccess)
  mapM_ absent [a,b,obj]
  mapM_ exists [keep,sym,helper '1']
  forM_ [old,recent] (\p -> B.writeFile p (B.replicate 800000 1))
  now <- getCurrentTime
  setAccessTime old (addUTCTime (-100) now)
  Cache.command ["gc","--max-mib=1"]
  absent old
  exists recent
  setEnv "FPR_CACHE_MAX_MIB" "0"
  Cache.withCache (absent recent)
  writeFile a "payload"
  key <- Cache.intern dir a
  writeFile (dir </> "blobs" </> key) "bad"
  verdict <- try (Cache.command ["doctor"]) :: IO (Either ExitCode ())
  expect "doctor must reject corruption" (case verdict of Left (ExitFailure _) -> True; _ -> False)
  gc
  putStrLn "artifact cache OK"
