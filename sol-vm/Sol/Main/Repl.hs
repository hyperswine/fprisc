{-# LANGUAGE ScopedTypeVariables #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Sol.Main.Repl — interactive Sol REPL (`sol --repl`).
-- One command, one transaction (docs/2026-10-29-SOL-REPL-DESIGN.md).

module Sol.Main.Repl where

import Control.Exception (AsyncException (UserInterrupt), Handler (..), IOException, catches, throwIO, try)
import Control.Monad (when)
import Data.Char (isSpace)
import Data.IORef
import Data.List (isInfixOf, isPrefixOf)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import qualified Data.Set as S
import Data.Time.Clock.POSIX (getPOSIXTime)
import Infer.Session (CheckedDefinitions)
import Safety (trustedLibraryChecker)
import Sol.Bytecode (BProg)
import Sol.Cache (Prepared (..))
import Sol.Diagnostic (diagnostic)
import qualified Sol.Gpu as Gpu
import Sol.HandJIT (JitCtx, initJIT, withBinderSigs)
import Sol.Lang
import Sol.Main.Imports (expandUses)
import Sol.Main.Statements (appendCommand)
import Sol.Main.Tx (TxAttemptConfig (..), runTxAttempts)
import qualified Sol.ScriptIO as ScriptIO
import Sol.Txn
import qualified Sol.VM as VM
import qualified System.Console.Haskeline as HL
import System.Directory (getCurrentDirectory, getTemporaryDirectory)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath ((</>))
import System.IO (hGetLine, hIsTerminalDevice, hPutStr, hPutStrLn, stderr, stdin)
import System.IO.Error (ioeGetErrorString, isUserError)
import Text.Megaparsec (errorBundlePretty, parse)

type CompileSessionFn =
  Maybe (IORef (Maybe CheckedDefinitions)) ->
  FilePath ->
  String ->
  [STop] ->
  [STop] ->
  [STop] ->
  S.Set Name ->
  IO Prepared

replMaxAttempts :: Int
replMaxAttempts = 12

runReplWith :: IO [STop] -> CompileSessionFn -> [String] -> IO ()
runReplWith loadPrelude compileSession scriptArgs = do
  tty <- hIsTerminalDevice stdin
  base <- getCurrentDirectory
  rt <- newRtCounts
  jitFlag <- lookupEnv "SOL_JIT"
  jc <- case jitFlag of
    Just "0" -> pure Nothing
    _ -> initJIT
  gpu <- Gpu.initGPU
  ptops <- loadPrelude
  isTrusted <- trustedLibraryChecker
  seenRef <- newIORef M.empty
  trustRef <- newIORef S.empty
  replMode <- lookupEnv "SOL_REPL_INCREMENTAL"
  checkRef <- newIORef Nothing
  let session = if replMode == Just "0" then Nothing else Just checkRef
  recoverScriptJournals "sol-repl"
  journalFile <- runJournalPath "sol-repl"
  tmp <- getTemporaryDirectory
  now <- getPOSIXTime
  let dataFile = tmp ++ "/sol-repl-" ++ show (floor (now * 1000000) :: Integer) ++ ".soldata"
  when tty $
    putStrLn "Sol 0.24.0-dev (scripting API 1) — one command, one transaction. Ctrl-D exits."
  -- Line editing, history and completion on a terminal (haskeline, GHCi's
  -- editor). The piped path stays raw hGetLine, so suites drive it
  -- unchanged. History lives with the other Sol state.
  (msettings, definedRef, accRef) <-
    if not tty
      then pure (Nothing, undefined, undefined) -- never forced: no completion reads them
      else do
        definedRef <- newIORef S.empty
        accRef <- newIORef ""
        hist <- (</> "repl-history") <$> stateDirectory
        let preludeNames = S.fromList (concatMap replTopName ptops)
        pure (Just (replSettings hist definedRef accRef preludeNames), definedRef, accRef)
  let
    loop isTty acc accepted buffer evalsDone defined = do
      rd <-
        if isTty
          then do
            got <- try (HL.runInputT (maybe HL.defaultSettings id msettings :: HL.Settings IO)
                          (HL.getInputLine (if null buffer then "sol> " else "...> ")))
                       :: IO (Either AsyncException (Maybe String))
            pure $ case got of
              Left UserInterrupt -> ReplCancel -- Ctrl-C at the prompt: drop the pending command, prompt again
              Left e -> ReplCrash e
              Right Nothing -> ReplEof
              Right (Just l) -> ReplInput l
          else do
            got <- try (hGetLine stdin) :: IO (Either IOException String)
            pure $ case got of
              Left _ -> ReplEof
              Right l -> ReplInput l
      case rd of
        ReplCrash e -> throwIO e
        ReplEof -> do
          when isTty (putStrLn "")
          exitWith ExitSuccess
        ReplCancel -> loop isTty acc accepted "" evalsDone defined
        ReplInput line
          | all isSpace line && null buffer -> loop isTty acc accepted buffer evalsDone defined
          | otherwise -> do
              let buffer' = if null buffer then line ++ "\n" else buffer ++ line ++ "\n"
                  trial = acc ++ buffer'
                  commandParsed = parse program "<cmd>" buffer'
                  parsed = case (session, commandParsed) of
                    (Just _, Right command) -> Right (appendCommand (length acc) accepted command)
                    _ -> parse program "<repl>" trial
              case parsed of
                Left e
                  -- a def ending mid-'.' keeps the buffer and prompts for
                  -- more; a blank line while waiting is the way out
                  | "unexpected end of input" `isInfixOf` errorBundlePretty e ->
                      if all isSpace line && not (null buffer)
                        then do
                          hPutStrLn stderr "[repl] incomplete input discarded"
                          loop isTty acc accepted "" evalsDone defined
                        else loop isTty acc accepted buffer' evalsDone defined
                  | otherwise -> do
                      hPutStr stderr (errorBundlePretty e)
                      hPutStrLn stderr "[repl] input rejected"
                      loop isTty acc accepted "" evalsDone defined
                Right tops -> do
                  -- names THIS command adds: parse the new lines alone, so
                  -- the accumulated program's own definitions do not clash
                  -- with themselves
                  let cmdNames = case commandParsed of
                        Right ts -> S.fromList (concatMap replTopName ts)
                        Left _ -> S.empty
                      clash = S.toList (S.intersection cmdNames defined)
                  if not (null clash)
                    then do
                      hPutStrLn stderr ("[repl] already defined this session: " ++ unwords clash
                                        ++ " (restart the session to redefine)")
                      loop isTty acc accepted "" evalsDone defined
                    else do
                      r <- try (runReplCommandWith compileSession base scriptArgs dataFile journalFile
                                  ptops isTrusted seenRef trustRef rt jc gpu session
                                  trial tops evalsDone)
                      case r of
                        Left (_ :: ExitCode) ->
                          -- compile rejected the line: its diagnostics are
                          -- printed; the accumulated source stays as it was
                          loop isTty acc accepted "" evalsDone defined
                        Right evals' -> do
                          when (isJust msettings) $
                            writeIORef accRef trial >> writeIORef definedRef (S.union defined cmdNames)
                          loop isTty trial tops "" evals' (S.union defined cmdNames)
  loop tty "" [] "" 0 S.empty

-- top-level names a command defines (for the no-redefinition rule)
replTopName :: STop -> [Name]
replTopName (TBind n _ _ _) = [n]
replTopName (TType n _ _ _) = [n]
replTopName _ = []

-- one line read from the REPL input
data ReplLine = ReplInput String | ReplEof | ReplCancel | ReplCrash AsyncException

replSettings :: FilePath -> IORef (S.Set Name) -> IORef FilePath -> S.Set Name -> HL.Settings IO
replSettings hist definedRef accRef preludeNames =
  HL.setComplete (replComplete preludeNames definedRef accRef)
    HL.defaultSettings {HL.historyFile = Just hist, HL.autoAddHistory = True}

-- completion over everything the session has in scope: the prelude, the
-- names this session defined, and every `use` alias in the accumulated
-- program. Words break on everything but '.', so qualified names
-- (M.fromCsv) complete too.
replComplete :: S.Set Name -> IORef (S.Set Name) -> IORef FilePath -> HL.CompletionFunc IO
replComplete preludeNames definedRef accRef =
  HL.completeWord Nothing " \t(){}[]\",;|>:!@" $ \word -> do
    defined <- readIORef definedRef
    acc <- readIORef accRef
    let sessionNames = case parse program "<completion>" acc of
          Right ts -> S.fromList (concatMap replScopeName ts)
          Left _ -> S.empty
    pure [HL.simpleCompletion n | n <- S.toList (preludeNames <> defined <> sessionNames), word `isPrefixOf` n]

-- a declaration's spelling: definitions and types by name, uses by alias
replScopeName :: STop -> [Name]
replScopeName (TUse n _) = [n]
replScopeName t = replTopName t

-- compile the accumulated program, execute only the new evals, commit.
-- Panics/interrupts abort the command's transaction but still consume the
-- command (it is in the program text; never silently re-run later).
runReplCommandWith :: CompileSessionFn -> FilePath -> [String] -> FilePath -> FilePath -> [STop] -> (FilePath -> IO Bool)
                   -> IORef (M.Map FilePath String) -> IORef (S.Set FilePath) -> RtCounts
                   -> Maybe JitCtx -> Maybe Gpu.GpuCtx -> Maybe (IORef (Maybe CheckedDefinitions)) -> String -> [STop] -> Int -> IO Int
runReplCommandWith compileSession base scriptArgs dataFile journalFile ptops isTrusted seenRef trustRef rt jc gpu session trial tops evalsDone = do
  -- every command recompiles the whole session text, so its imports are
  -- spliced afresh: a module-dedup table left over from the previous
  -- command made every earlier `use` alias onto a copy that was no longer
  -- spliced (J.f unbound from the second command on)
  writeIORef seenRef M.empty
  writeIORef trustRef S.empty
  stampsRef <- newIORef []
  expanded <- expandUses 8 "" isTrusted trustRef seenRef stampsRef ".sol" base tops
  trusted <- readIORef trustRef
  prepared <- compileSession session "<repl>" trial ptops tops expanded trusted
  let Prepared cons shapes prog bprog runList sigs _ = prepared
  writeIORef VM.conNames
    [ ((t, v, ar), reverse (takeWhile (/= '.') (reverse c)))
    | (c, (t, v, ar)) <- M.toList cons, M.notMember c builtinCons
    ]
  let newRuns = drop evalsDone runList
      consTV = M.map (\(t, v, _) -> (t, v)) cons
      shapeNames = M.fromList [(tid, fields) | (fields, tid) <- M.toList shapes]
  if null newRuns
    then pure (length runList) -- pure definitions: nothing to execute or commit
    else do
      let done = pure (length runList)
      preparedJit <- traverse (withBinderSigs sigs) jc
      (replExecCommit base scriptArgs dataFile journalFile consTV shapeNames
         bprog prog preparedJit gpu cons newRuns rt (0 :: Int)
         >> done) `catches`
        [ Handler (\(ScriptIO.ScriptExit code) -> exitWith (ExitFailure code)),
          Handler (\UserInterrupt ->
            diagnostic "[repl] interrupted — command aborted, its transaction discarded" >> done),
          Handler (\(e :: IOException) -> do
            let msg = if isUserError e then ioeGetErrorString e else show e
            hPutStrLn stderr (if "*** SOL PANIC" `isPrefixOf` msg then msg else "*** SOL PANIC: " ++ msg ++ " ***")
            done)
        ]

-- the command's own mini runTxLoop: fresh transaction, run the new evals,
-- commit; clean conflicts retry the command, guarded refusals stop it
replExecCommit :: FilePath -> [String] -> FilePath -> FilePath -> M.Map Name (Int, Int) -> M.Map Int [Name] -> BProg -> Prog -> Maybe JitCtx -> Maybe Gpu.GpuCtx -> M.Map Name (Int, Int, Int) -> [Name] -> RtCounts -> Int -> IO ()
replExecCommit base scriptArgs dataFile journalFile consTV shapeNames bprog prog jc gpu cons newRuns rt attempt =
  runTxAttempts TxAttemptConfig
    { txCfgRetryPolicy = GuardedRetry,
      txCfgMaxAttempts = replMaxAttempts,
      txCfgBase = base,
      txCfgScriptArgs = scriptArgs,
      txCfgDataFile = dataFile,
      txCfgJournalFile = journalFile,
      txCfgConsTV = consTV,
      txCfgShapeNames = shapeNames,
      txCfgBProg = bprog,
      txCfgCore = prog,
      txCfgJit = jc,
      txCfgInitGpu = pure gpu,
      txCfgCons = cons,
      txCfgTopNames = newRuns,
      txCfgRt = rt,
      txCfgDumpTabStats = False,
      txCfgAllowForceRetry = False,
      txCfgCommitOnExit = False,
      txCfgExitOnFailure = False,
      txCfgRetryNoun = "command",
      txCfgDeferredRun = False
    } attempt
