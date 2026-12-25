-- Intent: run a program to its end or to its deadline, whichever comes first,
-- with everything it printed on disk before anybody judges it. An emulator
-- ignores the polite signals and a hung program may have children, so the
-- deadline kills the whole process group, and so does the end of the runner.
module Process (Call (..), Ending (..), call, pool) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import qualified Data.ByteString.Char8 as B
import qualified Data.Map.Strict as Map
import Data.Foldable (for_)
import GHC.Clock (getMonotonicTime)
import System.Environment (getEnvironment)
import System.Exit
import System.IO
import System.Posix.Signals (sigKILL, signalProcess, signalProcessGroup)
import System.Process

-- `settings` are added to the runner's own environment; what the program prints
-- goes to `trace`.out and `trace`.err
data Call = Call { program :: FilePath, arguments :: [String], settings :: [(String, String)], seconds :: Double, trace :: FilePath }

data Ending = Exited Int | Signalled Int | Late | Unstarted String deriving (Eq, Show)

-- text comes back as bytes, one Char each, as Terms keeps it
call :: Call -> IO (Ending, String, String)
call c = do
  outer <- getEnvironment
  let env' = settings c ++ filter ((`notElem` map fst (settings c)) . fst) outer
  ending <- withFile "/dev/null" ReadMode $ \nothing ->
    withBinaryFile (trace c ++ ".out") WriteMode $ \out ->
    withBinaryFile (trace c ++ ".err") WriteMode $ \err -> mask $ \restore -> do
      started <- try $ createProcess (proc (program c) (arguments c))
        { std_in = UseHandle nothing, std_out = UseHandle out, std_err = UseHandle err, env = Just env', create_group = True }
      case started of
        Left e -> pure (Unstarted (show (e :: IOException)))
        Right (_, _, _, h) -> do
          begun <- getMonotonicTime
          restore (watch h (begun + seconds c)) `onException` end h
  (,,) ending <$> printed ".out" <*> printed ".err"
  where
    printed kind = B.unpack <$> B.readFile (trace c ++ kind)
    -- polled, because a runner started by `runghc` may have one thread only
    watch h limit = getProcessExitCode h >>= \code -> case code of
      Just ExitSuccess -> pure (Exited 0)
      Just (ExitFailure n) -> pure (if n < 0 then Signalled (negate n) else Exited n)
      Nothing -> do
        now <- getMonotonicTime
        if now > limit then Late <$ end h else threadDelay 10000 >> watch h limit
    end h = do
      leader <- getPid h
      -- both: a child that has only just been forked leads no group yet
      for_ leader $ \p -> forM_ [signalProcessGroup, signalProcess] $ \send -> try (send sigKILL p) :: IO (Either IOException ())
      void (try (gone h) :: IO (Either IOException ()))
    gone h = getProcessExitCode h >>= maybe (threadDelay 10000 >> gone h) (const (pure ()))

-- The answers in the jobs' order, at most n jobs at a time. When one throws, no
-- other is begun and its exception is thrown here once the running ones ended;
-- when this thread is interrupted, the running ones are stopped.
pool :: Int -> [IO a] -> IO [a]
pool n jobs = do
  queue <- newMVar (zip [0 :: Int ..] jobs)
  answers <- newMVar Map.empty
  trouble <- newMVar []
  let next = modifyMVar queue (\q -> pure (drop 1 q, take 1 q))
      work = next >>= mapM_ (\(i, job) -> try job >>= \r -> case r of
        Right a -> modifyMVar_ answers (pure . Map.insert i a) >> work
        Left e -> modifyMVar_ queue (const (pure [])) >> modifyMVar_ trouble (pure . (e :)))
  mask $ \restore -> do
    workers <- replicateM (min n (length jobs)) $ do
      ended <- newEmptyMVar
      thread <- forkIOWithUnmask (\open -> open work `finally` putMVar ended ())
      pure (thread, ended)
    let wait = mapM_ (readMVar . snd) workers
    restore wait `onException` (mapM_ (killThread . fst) workers >> wait)
  first <- readMVar trouble
  mapM_ (throwIO :: SomeException -> IO ()) (take 1 (reverse first))
  Map.elems <$> readMVar answers
