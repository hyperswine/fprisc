{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Sol.Main.Tx — shared transaction attempt runner for scripts and the REPL.

module Sol.Main.Tx where

import Control.Exception (bracket, catch, finally, onException, throwIO)
import Control.Monad (forM_, unless, when)
import Data.IORef
import Data.List (intercalate)
import qualified Data.Map.Strict as M
import Sol.Bytecode (BProg)
import Sol.Cache (phaseIO)
import Sol.Diagnostic (diagnostic, verbose)
import qualified Sol.Gpu as Gpu
import Sol.HandJIT (JitCtx)
import Sol.Lang (Name, Prog)
import Sol.Main.Statements (immediateMainName, isImmediateStatement, statementIndex, statementLabel)
import qualified Sol.ScriptIO as ScriptIO
import Sol.Txn
import Sol.VM
import qualified Sol.VM as VM
import qualified Sol.VM.Debug as Debug
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitFailure, exitSuccess, exitWith)
import System.IO (hFlush, stdout)
import Compiler.Switch (envSwitch)

maxRetries :: Int
maxRetries = 12

-- Shared transaction attempt loop for both script execution (`runTxLoop`) and
-- REPL commands (`replExecCommit`). Keeps transaction setup, actor lifecycle,
-- commit/conflict reporting, and retry arithmetic in one place.
data TxAttemptConfig = TxAttemptConfig
  { txCfgRetryPolicy :: RetryPolicy,
    txCfgMaxAttempts :: Int,
    txCfgBase :: FilePath,
    txCfgScriptArgs :: [String],
    txCfgDataFile :: FilePath,
    txCfgJournalFile :: FilePath,
    txCfgConsTV :: M.Map Name (Int, Int),
    txCfgShapeNames :: M.Map Int [Name],
    txCfgBProg :: BProg,
    txCfgLinked :: BProg,
    txCfgCore :: Prog,
    txCfgJit :: Maybe JitCtx,
    txCfgInitGpu :: IO (Maybe Gpu.GpuCtx),
    txCfgCons :: M.Map Name (Int, Int, Int),
    txCfgTopNames :: [Name],
    txCfgRt :: RtCounts,
    txCfgDumpTabStats :: Bool,
    txCfgAllowForceRetry :: Bool,
    txCfgCommitOnExit :: Bool,
    txCfgExitOnFailure :: Bool,
    txCfgRetryNoun :: String,
    -- this attempt runs the work a committed statement deferred, not a statement
    txCfgDeferredRun :: Bool
  }

runTxAttempts :: TxAttemptConfig -> Int -> IO ()
runTxAttempts cfg attempt = bracket newTx txCleanup $ \tx -> do
  txSetRetryPolicy tx (txCfgRetryPolicy cfg)
  txSetSagaJournal tx (txCfgJournalFile cfg)
  fuel <- newIORef fuelQuantum
  preempts <- newIORef 0
  debug <- Debug.configure (txCfgBProg cfg)
  let observing = maybe False (const True) debug
  gpu <- if observing then pure Nothing else txCfgInitGpu cfg
  tabOn <- envSwitch True "SOL_TABLE"
  tab <- if observing || not tabOn then pure Nothing else Just <$> newIORef M.empty
  actors <- VM.newActorRuntime
  requestedExit <- newIORef (Nothing :: Maybe Int)
  pendingResults <- newIORef []
  dry <- readIORef VM.dryRunMode
  unless (txCfgDeferredRun cfg) VM.deferBegin
  let program = if observing then txCfgBProg cfg else txCfgLinked cfg
      env = VMEnv (txCfgBase cfg) (txCfgDataFile cfg) (txCfgConsTV cfg) (txCfgShapeNames cfg) program (txCfgCore cfg) (if observing then Nothing else txCfgJit cfg) gpu tab (mkHal (txCfgCons cfg) (txCfgScriptArgs cfg) tx preempts (txCfgRt cfg)) fuel preempts tx actors debug
      cleanup = VM.shutdownActorRuntime actors
  res <- (do
    when (txCfgDeferredRun cfg) (VM.runDeferred env)
    (forM_ (txCfgTopNames cfg) $ \n -> do
      v <- execFn env n []
      -- An auto-run `main` that answers an Int ends the run with it as the
      -- exit status, as a native program's main does (std/test's `run`
      -- answers 0 or 1), through the same path as Script.exit.
      when (n `elem` ["main", immediateMainName]) $ case v of
        VInt k | k > 0 && k <= 255 -> throwIO (ScriptIO.ScriptExit (fromInteger k))
        _ -> pure ()
      forM_ (statementIndex n) $ \i -> modifyIORef' pendingResults ((i, v) :)) `catch` \(ScriptIO.ScriptExit code) -> writeIORef requestedExit (Just code)
    when (txCfgDumpTabStats cfg) $ do
      statsFlag <- envSwitch False "SOL_TABLE_STATS"
      when statsFlag $ VM.dumpTabStats env
    -- Every attempt owns its actor world. Actors still live at the boundary
    -- are cancelled and joined before commit or retry, so they cannot retain
    -- a discarded TxState or leave messages for the next attempt.
    liveA <- VM.liveSpawnedActors actors
    unless (null liveA) $
      diagnostic ("[sol] WARNING: " ++ show (length liveA) ++ " spawned actor(s) still running at the transaction boundary — "
                  ++ "cancelling them before the transaction boundary "
                  ++ "(join first: have each send a done message and receive it before the script ends)")
    cleanup
    txCleanupProcesses tx
    code <- maybe 0 id <$> readIORef requestedExit
    if not (txCfgCommitOnExit cfg) && code /= 0
      then throwIO (ScriptIO.ScriptExit code)
      else do
        forced <- if txCfgAllowForceRetry cfg
          then maybe 0 read <$> lookupEnv "SOL_FORCE_RETRY"
          else pure (0 :: Int)
        if attempt < forced
          then pure (Conflict ["<forced>"]) -- discard this attempt's effects
          else if dry
            then do
              -- a dry run commits nothing: say what would have landed
              queued <- txPendingBrief tx
              later <- VM.deferPending
              let label = case txCfgTopNames cfg of n : _ -> statementLabel n; [] -> "the script"
              putStrLn ("[sol --dry-run] " ++ label ++ ": " ++ (if null queued && null later then "nothing to commit" else "would commit " ++ show (length queued) ++ " effect(s)" ++ (if null later then "" else ", then run " ++ show (length later) ++ " deferred step(s)")))
              mapM_ (putStrLn . ("  " ++)) queued
              mapM_ (putStrLn . ("  deferred: " ++)) later
              hFlush stdout
              _ <- undoNow tx
              rollbackSaga tx
              pure (Committed 0 0 False False)
          else phaseIO "transaction-commit" (commit tx (txCfgJournalFile cfg))) `onException` (cleanup `finally` (undoNow tx >> rollbackSaga tx))
  case res of
    Committed n ncmd sfail efail -> do
      -- what the statement did at once stays done
      _ <- txKeepDone tx
      -- the receipt names every effect class that landed: files AND the
      -- deferred commands that ran inside the commit (a script that only
      -- queued commands still did something at commit)
      let cmds = if ncmd > 0 then " + " ++ show ncmd ++ " deferred command(s)" else ""
      when ((n > 0 || ncmd > 0) && not sfail && not efail) $ verbose ("[sol] committed " ++ show n ++ " file(s)" ++ cmds ++ " (file transaction committed; external commands are not atomic)")
      when (sfail && not efail) $ diagnostic ("[sol] committed " ++ show n ++ " file(s); NOT atomic: a deferred command failed (later queued commands skipped; file effects all applied)")
      when efail $ diagnostic ("[sol] committed " ++ show n ++ " file(s); FAILED: a file effect did not reach its goal state (named above; later queued commands skipped)")
      -- if the run left the transaction at any point, say so plainly: the
      -- file commit does not make immediate external effects atomic
      total <- rtTotal (txCfgRt cfg)
      quiet <- rtQuiet (txCfgRt cfg)
      when (total > 0 && not quiet) $ do
        -- by mutation class: an observation changed nothing, so it does not
        -- make the run non-atomic; it only means a conflict is not retried
        (looked, kept, changed) <- rtByClass (txCfgRt cfg)
        unless (null changed) $ do
          kinds <- rtReport (txCfgRt cfg)
          diagnostic ("[sol] NOT atomic overall: " ++ show total
                      ++ " realtime escape(s) — " ++ intercalate ", " kinds)
        -- a compensable operation would have been taken back had the
        -- statement failed; now that it committed, it stays
        when (null changed && not (null kept)) $
          verbose ("[sol] done at once, outside the file transaction, and kept: " ++ intercalate ", " kept)
        when (null changed && not (null looked)) $
          verbose ("[sol] observed outside the transaction (not a snapshot; a conflict fails without a re-run): " ++ intercalate ", " looked)
      -- `log` lines mean what they say happened: only a run whose every
      -- effect reached its goal state emits them, once, after the commit
      logs <- txTakeLogs tx
      if sfail || efail
        then do
          unless (null logs) $ diagnostic ("[sol] " ++ show (length logs) ++ " log line(s) withheld: the commit did not complete")
          when (txCfgExitOnFailure cfg) exitFailure
        else do
          -- work the statement deferred runs now, as immediate work of its
          -- own: never retried, and a failure leaves the statement committed
          later <- if txCfgDeferredRun cfg || dry then pure [] else VM.deferPending
          unless (null later) $ do
            quietRt <- newQuietRtCounts
            runTxAttempts cfg { txCfgDeferredRun = True, txCfgRt = quietRt, txCfgMaxAttempts = 1, txCfgTopNames = []
                              , txCfgAllowForceRetry = False, txCfgDumpTabStats = False, txCfgCommitOnExit = False } 0
              `onException` diagnostic ("[sol] deferred work failed after its statement committed (" ++ intercalate ", " later ++ "); the statement's own effects stay applied")
          unless (txCfgDeferredRun cfg) VM.deferCommitNotes
          -- a statement's result exists once its statement has committed,
          -- and its deferred values are settled by then
          readIORef pendingResults >>= mapM_ (\(i, v) -> VM.settleDeferred v >>= recordStatementResult i)
          mapM_ putStrLn logs >> hFlush stdout
          -- Script.exit ends the run here: later statements do not start
          when (txCfgCommitOnExit cfg) $ do
            code <- readIORef requestedExit
            case code of
              Just 0 -> exitSuccess
              Just c -> exitWith (ExitFailure c)
              Nothing -> pure ()
    Conflict stale -> do
      unsafe <- txRetryRefusal tx
      -- take back what the attempt did at once; it may run again only if
      -- every inverse succeeded
      notUndone <- undoNow tx
      rollbackSaga tx `finally` txCleanup tx
      unless (null notUndone) $ do
        diagnostic ("[sol] conflict on " ++ show stale ++ "; the statement is not re-run, because not everything it did at once could be taken back")
        when (txCfgExitOnFailure cfg) exitFailure
      unless (null unsafe) $ do
        diagnostic ("[sol] conflict on " ++ show stale ++ "; guarded retry refused after immediate external effects: " ++ intercalate ", " unsafe)
        diagnostic "[sol] partial external execution may have occurred; buffered file effects were discarded. Mark only known repeatable work with Script.replayable/Proc.queryReplayable, or explicitly select --retry-policy=legacy."
        when (txCfgExitOnFailure cfg) exitFailure
      when (null unsafe && null notUndone) $ retry stale
  where
    -- run the inverses of the attempt's compensable operations, newest first
    undoNow tx = do
      failed <- txRunUndo tx
      forM_ failed $ \why -> diagnostic ("[sol] could not undo: " ++ why)
      pure failed
    maxA = txCfgMaxAttempts cfg
    noun = txCfgRetryNoun cfg
    retry stale
      | attempt + 1 >= maxA = do
          let suffix = if null noun then "" else "; effects discarded"
              onWhat = if null noun then "" else " on this " ++ noun
          diagnostic ("[sol] giving up" ++ onWhat ++ " after " ++ show maxA ++ " attempts (conflicts on " ++ show stale ++ ")" ++ suffix)
          when (txCfgExitOnFailure cfg) exitFailure
      | otherwise = do
          let label = if null noun then "" else " " ++ noun
          diagnostic ("[sol] conflict on " ++ show stale ++ " — retrying" ++ label ++ " (attempt " ++ show (attempt + 2) ++ ")")
          runTxAttempts cfg (attempt + 1)

-- Each `>` statement is its own transaction, run in file order: snapshot,
-- journal, commit, and on a read-set conflict re-run THAT statement only.
-- A later statement sees what earlier ones committed. A `>!` statement is
-- immediate: its realtime operations run at once and are not announced, its
-- ordinary effects still commit when it ends, and it is never retried.
-- A panic stops the run; statements already committed stay committed.
-- (docs/2026-11-26-SOL-PROGRESSIVE-COMMITS.md)
runTxLoop :: RetryPolicy -> FilePath -> [String] -> FilePath -> FilePath -> M.Map Name (Int, Int) -> M.Map Int [Name] -> BProg -> Prog -> Maybe JitCtx -> M.Map Name (Int, Int, Int) -> [Name] -> RtCounts -> Int -> IO ()
runTxLoop = runTxLoopWithHooks (const (pure False)) (const (pure ()))

runTxLoopWithHooks :: (Name -> IO Bool) -> (Name -> IO ()) -> RetryPolicy -> FilePath -> [String] -> FilePath -> FilePath -> M.Map Name (Int, Int) -> M.Map Int [Name] -> BProg -> Prog -> Maybe JitCtx -> M.Map Name (Int, Int, Int) -> [Name] -> RtCounts -> Int -> IO ()
runTxLoopWithHooks shouldSkip onCommitted retryPolicy base scriptArgs dataFile journalFile consTV shapeNames bprog core jc cons topNames _ attempt = do
  -- The linked instructions are immutable. Share them across statements
  -- and retries, while each attempt still owns its frames and debug state.
  let linked = VM.linkCalls core bprog
  forM_ topNames $ \n -> do
    skip <- shouldSkip n
    dry <- readIORef VM.dryRunMode
    -- a dry run cannot go past a statement that acts at once
    when (dry && not skip && isImmediateStatement n) $ do
      putStrLn ("[sol --dry-run] stops at " ++ statementLabel n ++ ": it acts immediately, and a dry run changes nothing")
      dryRunPlan
      exitSuccess
    unless skip $ do
      let immediate = isImmediateStatement n
      rt <- if immediate then newQuietRtCounts else newStrictRtCounts
      runTxAttempts TxAttemptConfig
        { txCfgRetryPolicy = retryPolicy,
          txCfgMaxAttempts = if immediate then 1 else maxRetries,
          txCfgBase = base,
          txCfgScriptArgs = scriptArgs,
          txCfgDataFile = dataFile,
          txCfgJournalFile = journalFile,
          txCfgConsTV = consTV,
          txCfgShapeNames = shapeNames,
          txCfgBProg = bprog,
          txCfgLinked = linked,
          txCfgCore = core,
          txCfgJit = jc,
          txCfgInitGpu = phaseIO "gpu-init" Gpu.initGPU,
          txCfgCons = cons,
          txCfgTopNames = [n],
          txCfgRt = rt,
          txCfgDumpTabStats = True,
          txCfgAllowForceRetry = not immediate,
          txCfgCommitOnExit = True,
          txCfgExitOnFailure = True,
          txCfgRetryNoun = if length topNames > 1 then "statement" else "",
          txCfgDeferredRun = False
        } attempt
      -- a dry run committed nothing, so no stage is marked done
      unless dry (onCommitted n)
