{-# LANGUAGE LambdaCase, PatternSynonyms, ScopedTypeVariables #-}

-- Intent: The `sol` command, from its arguments to a script's run. `runFileWith` loads
-- a script and its libraries, has it compiled (`compilePrepared`, behind the compile
-- cache) and runs its statements. `compileScriptSession` is the whole pipeline, for
-- scripts and for the REPL. The checks are those of the native compiler, given Sol's
-- own tables (`solBuiltins`, `halArities`); each group (names, structures, effects,
-- preconditions, types, safety, statements, linearity) stops the compile by itself, in
-- that order, so that a message is never about a program that an earlier check would
-- have refused. A compile against a part of the prelude is a trial: where it fails,
-- the program is compiled again with all of it, for the message.
--
-- Main.hs — `sol script.sol`
--
-- Pipeline (front half reused verbatim from the FPRISC compiler):
--   prelude + script --> parse --> linearity check --> desugar --> lambda
--   lift --> BYTECODE (instead of RISC-V asm) --> Sol VM
--
-- The whole run is one transaction: reads snapshot host files, writes are
-- buffered, and at exit we lock / validate / commit / unlock. A validation
-- failure retries only when the external-effect policy permits — see Txn.hs.

module Sol.Main
  ( module Sol.Main,
    module Sol.Main.Statements,
    module Sol.Main.Imports,
    module Sol.Main.Tx,
    module Sol.Main.Repl,
  )
where

import qualified Compiler.Editor as Editor
import Control.DeepSeq (force)
import Control.Exception (AsyncException (UserInterrupt), IOException, SomeAsyncException, SomeException, catch, evaluate, fromException, throwIO, try)
import Control.Monad (forM_, unless, when)
import Control.Monad.State.Strict (runState)
import qualified Data.Binary as Bin
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Char (isSpace)
import Data.Foldable (toList)
import Data.IORef
import Data.List (intercalate, isInfixOf, isPrefixOf, stripPrefix)
import qualified Data.Map.Strict as M
import Data.Maybe (isNothing)
import qualified Data.Set as S
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word8)
import Core.Identity (Namespace (..))
import qualified Diagnostic.Render as SourceDiagnostic
import Frontend.Desugar.Typed (checkedDeclines, prepareChecked, specializeCheckedSourceFor, specializedTops)
import Frontend.Parser (immediateMarker)
import GHC.IO.Encoding (setLocaleEncoding)
import Infer (builtinLinShapesFor)
import Infer.Handles (oldHandleNote)
import Infer.Result
import Infer.Session (CheckedDefinitions)
import Ownership.Shape (noUses, underNames)
import Sol.Specialize (specializeFunctions)
import Numeric (showHex)
import Compiler.Compile.Support (impureViewPrimitives)
import Effects (EffectEnv (..), EffectResult, checkEffectsIn, formatMutationReport, solPrimitiveClasses, solPrimitiveLabels, effectDiagnostics, formatBlockRequirements, formatCapabilityReport, formatEffectsReport, formatPlanReport, formatRequirementsReport, fileHasEffects, lowerEffectsTraced)
import Precond (PreInts (..), Tier (..), applyPreconds, expandRefined, plainName, preInts, preTable, refinedCtors, refinedErrors, refinedTable, refusals, shownName, validatePre, validatePreUses)
import Safety (checkActorSafety, safetyDiagnostics, safetySuggestions, trustedLibraryChecker)
import Sol.Bytecode
import Sol.Cache (Prepared (..), cached, cachedPrelude, checkedLibraries, phase, phaseIO, recordCheckedLibraries)
import Sol.Diagnostic (diagnostic, tryBufferedDiagnostics, verbose, withBufferedDiagnostics)
import qualified Sol.Cap as Cap
import Frontend.Normalize (fileFeatures)
import qualified Sol.Digest as Digest
import qualified Sol.Gpu as Gpu
import qualified Sol.Hal as Hal
import Sol.HandJIT (JitCtx, initJIT, withBinderSigs, reportJitStats)
import Sol.Infer (builtinNames, inferChecked, inferResult, inferSession, solBuiltins)
import Sol.Lang
import Compile (checkUnknownTypes)
import qualified Infer.Builtins as Native
import Sol.Main.Imports
import Sol.Main.Repl
import Sol.Main.Statements
import Sol.Main.Tx
import Sol.Mod (parseCachedSource)
import Sol.Preamble (halArities, prelude)
import qualified Sol.ScriptIO as ScriptIO
import qualified Sol.Serial as Serial
import Sol.Slice (injectedNames, mentions, orderedShapes, shapeSeed, sliceIndices)
import Sol.TypedLower (lowerTypedSolWithSigs)
import Sol.JitSSA (projectBinderSigs)
import Sol.Txn
import Sol.Val (Value (..), pattern VStr)
import Sol.VM hiding ()
import qualified Sol.VM as VM
import Sol.Width (widthReport)
import Struct (erasePSig, expandStructs, sigTable, specialize, structTable)
import System.Directory (canonicalizePath, createDirectoryIfMissing, doesFileExist, getCurrentDirectory, getTemporaryDirectory, removeFile)
import System.Environment (getArgs, lookupEnv)
import System.Exit (ExitCode (..), exitFailure, exitSuccess, exitWith)
import System.FilePath ((</>), dropExtension, takeBaseName, takeDirectory, takeExtension)
import System.IO (hPutStrLn, hSetEncoding, mkTextEncoding, stderr, stdin, stdout)
import System.IO.Error (ioeGetErrorString, isUserError)
import System.IO.Unsafe (unsafeInterleaveIO)
import Text.Megaparsec (errorBundlePretty, parse)
import Text.Read (readMaybe)
import Compiler.Switch (envSwitch)

main :: IO ()
main = runScript `catch` ioFailure `catch` interrupted `catch` aborted
  where
    ioFailure :: IOException -> IO ()
    ioFailure e = diagnostic ("[sol] " ++ if isUserError e then ioeGetErrorString e else show e) >> exitFailure
    interrupted :: AsyncException -> IO ()
    interrupted UserInterrupt = diagnostic "[sol] interrupted" >> exitWith (ExitFailure 130)
    interrupted e = throwIO e
    aborted (ScriptIO.ScriptAbort code) = exitWith (ExitFailure code)

runScript :: IO ()
runScript = do
  -- UTF-8 that writes a string's escaped raw bytes (U+DC80..U+DCFF, from
  -- `chr 233` or a slice inside a character) back as those bytes, as native
  -- prints them (Sol.Val.encodeRoundTrip)
  roundTrip <- mkTextEncoding "UTF-8//ROUNDTRIP"
  setLocaleEncoding roundTrip
  mapM_ (`hSetEncoding` roundTrip) [stdout, stderr, stdin]
  as <- getArgs
  case as of
    ["--help"] -> putStrLn solHelp
    ["-h"] -> putStrLn solHelp
    ["--version"] -> putStrLn "Sol 0.25.0-dev (scripting API 1)"
    ["state"] -> maintainState False
    ["recover"] -> maintainState True
    ("--repl" : rest) -> runRepl rest
    ("-e" : expr : rest) -> runEval expr rest
    ("--eval" : expr : rest) -> runEval expr rest
    _ -> runFile as

runRepl :: [String] -> IO ()
runRepl = runReplWith preludeTops compilePreparedSession

runReplCommand :: FilePath -> [String] -> FilePath -> FilePath -> [STop] -> (FilePath -> IO Bool)
               -> IORef (M.Map FilePath String) -> IORef (S.Set FilePath) -> RtCounts
               -> Maybe JitCtx -> Maybe Gpu.GpuCtx -> Maybe (IORef (Maybe CheckedDefinitions)) -> String -> [STop] -> Int -> IO Int
runReplCommand = runReplCommandWith compilePreparedSession

runFile :: [String] -> IO ()
runFile as = do
  let (editor,args,root) = editorArguments as
  Editor.run editor root $ \report -> runFileWith report editor args

-- Compiler options end at the script path (or --). A script argument named
-- --editor-json must never turn an ordinary run into an editor-only check.
editorArguments :: [String] -> (Bool,[String],FilePath)
editorArguments = go False []
  where
    go enabled flags [] = (enabled,reverse flags,"<input>")
    go enabled flags ("--":file:rest) = (enabled,reverse flags ++ ("--":file:rest),file)
    go _ flags ("--editor-json":rest) = go True flags rest
    go enabled flags ("--allow":g:rest) = go enabled (g:"--allow":flags) rest
    go enabled flags ("--redo":k:rest) = go enabled (k:"--redo":flags) rest
    go enabled flags (arg:rest)
      | "--" `isPrefixOf` arg = go enabled (arg:flags) rest
      | otherwise = (enabled,reverse flags ++ (arg:rest),arg)

data SolMode = ModeRun | ModeAsm | ModeRequirements | ModeEffects | ModePlan | ModeCheck deriving (Eq)

runFileWith :: Editor.Report -> Bool -> [String] -> IO ()
runFileWith report editor as0 = do
  Editor.builtins report solBuiltins
  configured <- maybe "guarded" id <$> lookupEnv "SOL_RETRY_POLICY"
  -- what the run may reach: `--allow KIND=VALUE` (repeatable), else the
  -- project's [grants] for this script; `--sandbox` takes only the command
  -- line (docs/2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md §5.2, §6.1)
  -- `--dry-run`, `--redo KEY` (repeatable), `--allow KIND=VALUE` (repeatable),
  -- and `--sandbox`, in any order before the script
  let scanPreArgs dry redos grants sb = \case
        "--dry-run" : rest -> scanPreArgs True redos grants sb rest
        "--redo" : k : rest -> scanPreArgs dry (k : redos) grants sb rest
        flag : rest | Just k <- stripPrefix "--redo=" flag -> scanPreArgs dry (k : redos) grants sb rest
        "--allow" : g : rest -> scanPreArgs dry redos (g : grants) sb rest
        flag : rest | Just g <- stripPrefix "--allow=" flag -> scanPreArgs dry redos (g : grants) sb rest
        "--sandbox" : rest -> scanPreArgs dry redos grants True rest
        flag : rest | "--" `isPrefixOf` flag, flag /= "--" ->
          let (d, ks, gs, s, kept) = scanPreArgs dry redos grants sb rest
           in (d, ks, gs, s, flag : kept)
        rest -> (dry, reverse redos, reverse grants, sb, rest)
      (dryRun, redoKeys, allowed, sandbox, as') = scanPreArgs False [] [] False as0
  writeIORef VM.dryRunMode dryRun
  (mode, traceTarget, resumeMode, retryPolicy, path, scriptArgs) <- case parseRetryPolicy configured >>= \policy -> parseSolArgs ModeRun Nothing False policy as' of
    Right options -> pure options
    Left why -> diagnostic why >> exitFailure >> pure (ModeRun, Nothing, False, GuardedRetry, "", [])
  writeIORef Hal.scriptName (takeBaseName path)
  cwd <- getCurrentDirectory
  cliGrants <- either (\why -> diagnostic why >> exitFailure >> pure []) pure (mapM (Cap.parseGrant cwd) allowed)
  fileGrants <- if sandbox || not (null allowed) then pure [] else Cap.projectGrants path >>= either (\why -> diagnostic why >> exitFailure >> pure []) pure
  Cap.setGrants (cliGrants ++ fileGrants)
  Cap.setSandbox sandbox
  case mode of
    ModeRequirements -> runEffectInspection report path $ \p r allTs userTs ->
      let (helpers, _, entries) = inspectionBlocks allTs userTs
       in formatRequirementsReport p r userTs ++ formatBlockRequirements r helpers entries
            ++ formatCapabilityReport Cap.tokenFree ("capabilities" `elem` fileFeatures p userTs) userTs
            ++ mutationSection allTs userTs
    ModeEffects -> runEffectInspection report path (\p r allTs userTs -> formatEffectsReport p r userTs ++ mutationSection allTs userTs)
    ModePlan -> runEffectInspection report path $ \p r allTs userTs ->
      let (helpers, blocks, _) = inspectionBlocks allTs userTs
       in formatPlanReport p [(isImmediateStatement n, e) | (n, e) <- blocks] r helpers ++ mutationSection allTs userTs
    _ -> pure ()
  Hal.setTraceSink traceTarget
  case traceTarget of
    Just (Just traceFile) -> writeFile traceFile ""
    _ -> pure ()
  let dumpAsm = mode == ModeAsm
      checkOnly = mode == ModeCheck
      tracing = not (isNothing traceTarget)
  (srcText, (stageLabels, boundStages), prepared) <- phase "startup" $ do
    src <- phase "source" (readFile path >>= evaluate . force)
    Editor.source report path src
    utops <- phase "parse" $ do
      parsed <- parseCachedSource path src
      case parsed of
        Left err -> Editor.problem report "parse" err Nothing >> diagnostic err >> exitFailure >> pure []
        Right (_, tops) -> pure tops
    let stages = (statementStageLabels utops, statementResultIndices utops)
    seenRef <- newIORef M.empty
    trustRef <- newIORef S.empty
    stampsRef <- newIORef []
    -- Only canonicalize the approved library paths that match an imported
    -- module's filename, and defer until `use` actually runs.
    isTrusted <- unsafeInterleaveIO (phaseIO "library-paths" trustedLibraryChecker)
    expanded <- phase "imports" $ expandUsesWith report 8 "" isTrusted trustRef seenRef stampsRef (takeExtension path) (takeDirectory path) utops
    stamps <- reverse <$> readIORef stampsRef
    prep <- if editor || tracing then do
      trusted <- readIORef trustRef
      ptops <- preludeTops
      compileScriptWith report SliceNone Nothing path src ptops utops expanded trusted
    else cached path src prelude stamps $ do
      trusted <- readIORef trustRef
      ptops <- phase "prelude-parse" preludeTops
      compilePrepared path src ptops utops expanded trusted
    pure (src, stages, prep)
  when editor exitSuccess
  when checkOnly $ do
    putStrLn ("sol --check: " ++ path ++ " OK")
    exitSuccess
  let Prepared cons shapes prog bprog runList sigs _ display = prepared
  -- user constructors only (the builtins have their own spellings in render),
  -- by their BASE name: `L.O.Some` prints as `Some`
  VM.installDisplay shapes display
  when dumpAsm $ do
    forM_ (M.toList bprog) $ \(n, fn) -> putStrLn (disasm n fn)

  when (null runList && not dumpAsm) $
    verbose "[sol] note: no `> expr.` statements and no main; nothing to run"

  -- JIT: one native tier per process (hand-rolled x86-64 / A64, no
  -- LLVM); the compile cache survives STM retries.  SOL_JIT=0 disables
  -- it (the interpreter handles everything); any other value, including
  -- the historical "hand", selects it.
  jitOn <- envSwitch True "SOL_JIT"
  initialJit <- if jitOn then phaseIO "jit-init" initJIT else pure Nothing
  jc <- traverse (withBinderSigs sigs) initialJit

  let shapeNames = M.fromList [(tid, fields) | (fields, tid) <- M.toList shapes]
      consTV = M.map (\(t, v, _) -> (t, v)) cons
      dataFile = dropExtension path ++ ".soldata"
  journalFile <- if dumpAsm then pure "" else runJournalPath (dropExtension path)
  rt <- newRtCounts
  -- heal first: an earlier run of this script may have crashed mid-commit
  unless dumpAsm $ phaseIO "journal-recover" (recoverScriptJournals (dropExtension path))
  -- a panic ends the run with the clean SOL PANIC line and exit 1 — not
  -- the raw `fpr: user error (...)` wrapper. The panicking statement's
  -- effects are discarded (the exception leaves runTxAttempts before its
  -- commit call); statements that already committed stay committed, and
  -- later statements do not run (docs/2026-11-26-SOL-PROGRESSIVE-COMMITS.md).
  unless dumpAsm $ do
    (shouldSkip, onCommitted, onAllDone) <-
      if dryRun
        then pure (const (pure False), const (pure ()), pure ())
        else prepareStageJournal path srcText stageLabels boundStages resumeMode redoKeys
    r <- try (phase "execute" $ endLinksOnAbort $ runTxLoopWithHooks shouldSkip onCommitted retryPolicy (takeDirectory path) scriptArgs dataFile journalFile consTV shapeNames bprog prog jc cons runList rt 0) :: IO (Either IOException ())
    reportJitStats jc
    case r of
      -- a dry run finished no stage; what `Plan.record` noted is the plan
      Right () -> unless dryRun onAllDone >> dryRunPlan
      Left e -> do
        let msg = if isUserError e then ioeGetErrorString e else show e
        hPutStrLn stderr (if "*** SOL PANIC" `isPrefixOf` msg then msg else "*** SOL PANIC: " ++ msg ++ " ***")
        exitFailure

-- Child and Serial links live outside any transaction, so a statement that
-- aborts cannot roll them back: when the run ends any way but success, end
-- them, so no child outlives the script. Script.exit 0 is a success.
endLinksOnAbort :: IO a -> IO a
endLinksOnAbort act = act `catch` \(e :: SomeException) -> do
  case fromException e of
    Just ExitSuccess -> pure ()
    _ -> Serial.endAllLinks
  throwIO e

-- | Sol derives no costs: `@f.cost` of one of these functions says so, and any
-- other path of that form is a file's.
solCosts :: [STop] -> Costs
solCosts tops = Costs (\n -> if S.member n defined then Just notAnalysed else Nothing) True
  where defined = S.fromList [n | TBind n _ _ _ <- tops]

runEffectInspection :: Editor.Report -> FilePath -> (FilePath -> EffectResult -> [STop] -> [STop] -> String) -> IO ()
runEffectInspection report path formatter = do
  src <- readFile path >>= evaluate . force
  utops <- do
    parsed <- parseCachedSource path src
    case parsed of
      Left err -> diagnostic err >> exitFailure >> pure []
      Right (_, tops) -> pure tops
  seenRef <- newIORef M.empty
  trustRef <- newIORef S.empty
  stampsRef <- newIORef []
  isTrusted <- unsafeInterleaveIO trustedLibraryChecker
  expanded <- expandUsesWith report 8 "" isTrusted trustRef seenRef stampsRef (takeExtension path) (takeDirectory path) utops
  ptops <- preludeTops
  let (ptopsAll, utopsCore) = resolveCoreBuiltins (M.keysSet halArities) ptops expanded
      utopsX1 = aliasStructRefs utopsCore
      (_, utopsXP) = expandPathLits (solCosts utopsX1) (shapeTyTable utopsX1) (typeTyTable utopsX1) utopsX1
      nLib = length expanded - length utops
      userRaw = drop nLib utopsXP
      sigs = sigTable (ptopsAll ++ utopsXP)
      refined = refinedTable (ptopsAll ++ utopsXP)
      ctorRefs = refinedCtors refined (ptopsAll ++ utopsXP)
      (_, ptopsExp) = expandRefined refined ctorRefs <$> expandStructs sigs ptopsAll
      (_, topsExp) = expandRefined refined ctorRefs <$> expandStructs sigs utopsXP
      (_, userTopsExp) = expandRefined refined ctorRefs <$> expandStructs sigs userRaw
  trustedNames <- readIORef trustRef
  let trustedForEffects = trustedNames <> S.fromList [n | TBind n _ _ _ <- ptopsExp]
      userNames = rootFunctions utopsCore
  plain <- plainNames utops
  let effRes = checkEffectsIn solImpurePrimitives (EffectEnv (`S.member` trustedForEffects) (`S.notMember` userNames) plain (`M.lookup` solPrimitiveClasses) (`M.lookup` solPrimitiveLabels)) (map evalForSafety (ptopsExp ++ topsExp))
  putStr (formatter path effRes topsExp userTopsExp)
  if null (effectDiagnostics effRes) then exitSuccess else exitFailure

-- Stage labels by statement index. Statements are numbered as numberEvals
-- numbers them: every `> e.` and every result binding `x = > e.` takes the
-- next index, so the journal names the statement that actually ran.
-- Which names are defined in a file without the `effects` feature: a spliced
-- module's names by its own profile line (Sol.Main.Imports.moduleEffects),
-- every other name (the script's, its statements') by the script's.
plainNames :: [STop] -> IO (Name -> Bool)
plainNames utops = do
  modules <- readIORef moduleEffects
  let scriptOn = fileHasEffects "<eval>" utops
  pure (\n -> not (M.findWithDefault scriptOn n modules))

statementStageLabels :: [STop] -> M.Map Int String
statementStageLabels tops =
  M.fromList
    [ (i, lbl)
      | (i, e) <- zip [0 :: Int ..] (concatMap statementBody tops),
        Just lbl <- [extractStageLabel e]
    ]
  where
    statementBody = \case
      TEval e -> [e]
      TBind _ [] [] r | Just (_, e) <- resultBody r -> [e]
      _ -> []
    extractStageLabel = \case
      SMark _ x -> extractStageLabel x
      SBlock [SBind m [] _] x | m == immediateMarker -> extractStageLabel x
      SStage (SStrI [SegStr lbl]) _ -> Just lbl
      SStage (SMark _ (SStrI [SegStr lbl])) _ -> Just lbl
      _ -> Nothing

-- The indices of result-binding statements (`x = > e.`), numbered as above.
statementResultIndices :: [STop] -> S.Set Int
statementResultIndices tops =
  S.fromList [i | (i, isResult) <- zip [0 :: Int ..] (concatMap kind tops), isResult]
  where
    kind = \case
      TEval _ -> [False]
      TBind _ [] [] r | Just _ <- resultBody r -> [True]
      _ -> []

hexDigest :: BS.ByteString -> IO String
hexDigest bs = do
  h <- Digest.hash bs
  pure (concatMap (\w -> let x = showHex w "" in if length x < 2 then '0' : x else x) (BS.unpack h))

stageJournalPath :: FilePath -> IO FilePath
stageJournalPath scriptPath = do
  canon <- canonicalizePath scriptPath `catch` \(_ :: IOException) -> pure scriptPath
  dir <- (</> "stages") <$> stateDirectory
  createDirectoryIfMissing True dir
  key <- hexDigest (BL.toStrict (Bin.encode canon))
  pure (dir </> (take 24 key ++ ".stagejournal"))

prepareStageJournal :: FilePath -> String -> M.Map Int String -> S.Set Int -> Bool -> [String] -> IO (Name -> IO Bool, Name -> IO (), IO ())
prepareStageJournal path srcText stageLabels bound resumeMode redoKeys
  | M.null stageLabels && not resumeMode = pure (const (pure False), const (pure ()), pure ())
  | otherwise = do
      jPath <- stageJournalPath path
      srcHash <- hexDigest (BL.toStrict (Bin.encode srcText))
      (doneSet, earlierOps) <-
        if resumeMode
          then do
            ex <- doesFileExist jPath
            if not ex
              then do
                hPutStrLn stderr ("[sol --resume] no incomplete stage journal found for " ++ path ++ "; starting fresh")
                writeFile jPath ("hash:" ++ srcHash ++ "\n")
                pure (S.empty, [])
              else do
                ls <- lines <$> readFile jPath
                let savedHash = case ls of (l : _) -> stripPrefix "hash:" l; [] -> Nothing
                if savedHash /= Just srcHash
                  then do
                    hPutStrLn stderr ("[sol --resume] script source changed since last stage checkpoint for " ++ path ++ "; refusing to resume (re-run without --resume to start fresh)")
                    exitFailure
                  else do
                    let done = S.fromList [idx | l <- drop 1 ls, Just rest <- [stripPrefix "done:" l], let (numS, _) = break (== ':') rest, Just idx <- [readMaybe numS]]
                        saved = [(idx, v) | l <- drop 1 ls, Just rest <- [stripPrefix "result:" l], let (numS, enc) = break (== ':') rest, Just idx <- [readMaybe numS], Just v <- [readMaybe (drop 1 enc)]]
                        -- the irreversible operations of a stage that did
                        -- not finish: the last line for a key is its state
                        ops = [e | l <- drop 1 ls, Just rest <- [stripPrefix "op:" l], Just e <- [readMaybe rest]] :: [(Int, String, Maybe (Maybe VM.JournalValue))]
                    forM_ saved $ \(idx, v) -> Hal.recordStatementResult idx (VM.fromJournalValue v)
                    VM.opJournalLoad ops redoKeys
                    pure (done, ops)
          else do
            writeFile jPath ("hash:" ++ srcHash ++ "\n")
            pure (S.empty, [])
      let earlierKeys idx = nubOrd' [k | (i, k, _) <- earlierOps, i == idx]
          nubOrd' = go S.empty where
            go _ [] = []
            go seen (k : ks) | S.member k seen = go seen ks
                             | otherwise = k : go (S.insert k seen) ks
          shouldSkip n = case statementIndex n of
            Just idx | S.member idx doneSet -> do
              let lbl = M.findWithDefault ("#" ++ show idx) idx stageLabels
              hPutStrLn stderr ("[sol --resume] skipping completed stage \"" ++ lbl ++ "\"")
              VM.opJournalEnter Nothing []
              pure True
            -- a `>!` statement that is a stage journals its irreversible
            -- operations, so resuming it does not repeat them
            Just idx | isImmediateStatement n, Just lbl <- M.lookup idx stageLabels -> do
              VM.opJournalEnter (Just (idx, lbl, jPath)) (earlierKeys idx)
              pure False
            _ -> VM.opJournalEnter Nothing [] >> pure False
          -- A stage that binds a result is done only once its value is in
          -- the journal; one whose value cannot be kept runs again.
          onCommitted n = case statementIndex n of
            Just idx | Just lbl <- M.lookup idx stageLabels -> do
              result <- if idx `S.member` bound then Just . (>>= toJournalValue) <$> Hal.lookupStatementResult idx else pure Nothing
              case result of
                Nothing -> appendFile jPath ("done:" ++ show idx ++ ":" ++ lbl ++ "\n")
                Just (Just v) -> appendFile jPath ("result:" ++ show idx ++ ":" ++ show v ++ "\n" ++ "done:" ++ show idx ++ ":" ++ lbl ++ "\n")
                Just Nothing -> hPutStrLn stderr ("[sol] stage \"" ++ lbl ++ "\" binds a result that the stage journal cannot keep; --resume will run it again")
            _ -> pure ()
          onAllDone = do
            VM.opJournalEnter Nothing []
            ex <- doesFileExist jPath
            when ex (removeFile jPath `catch` \(_ :: IOException) -> pure ())
      pure (shouldSkip, onCommitted, onAllDone)

parseSolArgs :: SolMode -> Maybe (Maybe FilePath) -> Bool -> RetryPolicy -> [String] -> Either String (SolMode, Maybe (Maybe FilePath), Bool, RetryPolicy, FilePath, [String])
parseSolArgs _ tr res policy ("--asm":rest) = parseSolArgs ModeAsm tr res policy rest
parseSolArgs _ tr res policy ("--requirements":rest) = parseSolArgs ModeRequirements tr res policy rest
parseSolArgs _ tr res policy ("--effects":rest) = parseSolArgs ModeEffects tr res policy rest
parseSolArgs _ tr res policy ("--plan":rest) = parseSolArgs ModePlan tr res policy rest
parseSolArgs _ tr res policy ("--check":rest) = parseSolArgs ModeCheck tr res policy rest
parseSolArgs mode _ res policy ("--trace":rest) = parseSolArgs mode (Just Nothing) res policy rest
parseSolArgs mode _ res policy (flag:rest) | "--trace=" `isPrefixOf` flag =
  parseSolArgs mode (Just (Just (drop (length "--trace=") flag))) res policy rest
parseSolArgs mode tr _ policy ("--resume":rest) = parseSolArgs mode tr True policy rest
parseSolArgs mode tr res policy ("--":path:rest) = Right (mode,tr,res,policy,path,rest)
parseSolArgs mode tr res _ (flag:rest) | "--retry-policy=" `isPrefixOf` flag =
  parseRetryPolicy (drop (length "--retry-policy=") flag) >>= \policy -> parseSolArgs mode tr res policy rest
parseSolArgs mode tr res policy (path:rest)
  | not ("-" `isPrefixOf` path) = Right (mode,tr,res,policy,path,rest)
  | otherwise = Left ("unknown Sol option " ++ path ++ "; " ++ solUsage)
parseSolArgs _ _ _ _ _ = Left solUsage

solUsage :: String
solUsage = "usage: sol [--asm] [--requirements] [--effects] [--plan] [--check] [--trace[=FILE]] [--resume] [--redo KEY]... [--dry-run] [--allow KIND=VALUE]... [--sandbox] [--retry-policy=guarded|legacy] <script.sol> [args] | -e <expr> [args] | --repl [args]"

solHelp :: String
solHelp = unlines
  [ solUsage
  , "       sol --help | --version | state | recover"
  , "--requirements: inspect named coeffects and effects for each execution block without running."
  , "--effects: inspect declared effects, handler coverage, and effectful contracts without running."
  , "--plan: inspect stages, transaction boundaries, providers, handlers, and performs without running."
  , "--check: run full static checking (effects, preconditions, types, safety, linearity) without running."
  , "--trace[=FILE]: record runtime stage, managed provider, perform/forward, and handler exit events (redacting secrets)."
  , "--dry-run: run each `>` statement and commit nothing; list what would land and what was deferred. Stops at the first `>!` statement."
  , "--resume: resume an incomplete multi-stage workflow from its last committed stage checkpoint."
  , "--redo KEY: with --resume, run again an operation that started in the earlier run and did not finish."
  , "Script arguments follow the script, without shell interpretation."
  , "-e / --eval <expr>: evaluate a Sol expression or snippet in one transaction."
  , "--repl: interactive session; one command, one transaction (Ctrl-D exits)."
  , "state: list retained recovery journals and live/dead owners."
  , "recover: replay dead-owner journals; errors retain their recovery fences."
  , "State: SOL_STATE_DIR, XDG_STATE_HOME/sol, or ~/.local/state/sol."
  , "Cache: SOL_CACHE_DIR, XDG_CACHE_HOME/sol, or ~/.sol/cache."
  , "Recovery may complete previously committed external effects; see the Sol installation guide."
  ]

-- Statements are checked as clauses of `main`. A statement that only runs
-- `main` (`> main.`, `>! main.`, after the `>!` marker) adds nothing, and as
-- a clause it would read as `main = main`, so it is left out.
evalForSafety :: STop -> STop
evalForSafety (TEval e)
  | runsMain e = TEval (SVar "Unit")
  | otherwise = TBind "main" [] [] e
  where
    runsMain x = case x of
      SMark _ y -> runsMain y
      SVar "main" -> True
      SBlock [SBind m [] _] y | m == immediateMarker -> runsMain y
      _ -> False
evalForSafety (TBind _ [] [] r) | Just (_, e) <- resultBody r = evalForSafety (TEval e)
evalForSafety t = t

-- The parsed prelude. Parsing the ~450-line text costs ~30 ms; the result
-- depends only on this executable, so it is cached under the executable's
-- identity (Sol.Cache.cachedPrelude; SOL_CACHE=0 always parses).
preludeTops :: IO [STop]
preludeTops = do
  r <- cachedPrelude prelude (pure (either (Left . errorBundlePretty) (\ts -> Right ("", ts)) (parse program "<prelude>" prelude)))
  case r of
    Right (_, ts) -> pure ts
    Left e -> diagnostic e >> exitFailure >> pure []

-- Incremental prelude (docs/2026-10-29-SOL-INCREMENTAL-PRELUDE.md): compile
-- against only the prelude declarations the program can name (Sol.Slice).
-- The sliced compile is a trial: its diagnostics are held, and if it is
-- rejected for any reason the program is compiled again with the whole
-- prelude, exactly as before, so every diagnostic a user sees comes from
-- the full pipeline. SOL_INCREMENTAL=0 always compiles the whole prelude;
-- SOL_INCREMENTAL=trace reports slice sizes and fallbacks on stderr.
compilePrepared :: FilePath -> String -> [STop] -> [STop] -> [STop] -> S.Set Name -> IO Prepared
compilePrepared = compilePreparedSession Nothing

compilePreparedSession :: Maybe (IORef (Maybe CheckedDefinitions)) -> FilePath -> String -> [STop] -> [STop] -> [STop] -> S.Set Name -> IO Prepared
compilePreparedSession session path src ptops utops expanded trusted = do
  mode <- lookupEnv "SOL_INCREMENTAL"
  libMode <- lookupEnv "SOL_LIB_INCREMENTAL"
  let trace msg = when (mode == Just "trace") (hPutStrLn stderr ("[sol incremental] " ++ msg))
      -- spliced `use` libraries come first in the expanded program
      -- (expandUses), each renamed under its alias, dependencies included
      nLib = length expanded - length utops
      libPart = take nLib expanded
  -- checked-library verdicts (docs/2026-10-29-SOL-LIBRARY-CHECK-CACHE.md):
  -- only meaningful when the libraries were fully checked, so never under
  -- SOL_NO_SAFETY / SOL_NOTYPES / the notypes pragma
  cacheOff <- not <$> envSwitch True "SOL_CACHE"
  noSafety <- envSwitch False "SOL_NO_SAFETY"
  envNoTypes <- envSwitch False "SOL_NOTYPES"
  options <- mapM lookupEnv ["SOL_NOTYPES", "SOL_NO_SAFETY", "FPR_HOME", "FPR_PATH", "FPR_ALIASES", "FPR_NO_SPEC", "SOL_TYPED_CORE"]
  let pragmaNoTypes = any ("sol:notypes" `isPrefixOf`) (map (dropWhile (`elem` "# \t")) (take 20 (lines src)))
      libEligible = nLib > 0 && not cacheOff && libMode /= Just "0" && mode /= Just "0" && not noSafety && not envNoTypes && not pragmaNoTypes
  digest <- if not libEligible then pure "" else do
    h <- Digest.hash (BL.toStrict (Bin.encode (libPart, S.toList trusted)))
    pure (concatMap (\w -> let x = showHex w "" in if length x < 2 then '0' : x else x) (BS.unpack h))
  let opts = map (maybe "" id) options
      full = compileScript SliceNone path src ptops utops expanded trusted
      computeLibShapes :: [STop] -> [STop]
      computeLibShapes ctxTops =
        let (_, libX) = expandPathLits (solCosts libPart) (shapeTyTable libPart) (typeTyTable libPart) (aliasStructRefs libPart)
            (_, ctxX) = expandPathLits (solCosts ctxTops) (shapeTyTable ctxTops) (typeTyTable ctxTops) (aliasStructRefs ctxTops)
         in orderedShapes (collectShapes (snd (expandStructs (sigTable (ptops ++ ctxX)) libX)))
      -- the verdict: do the libraries compile ON THEIR OWN? A library that
      -- passes alone passes inside any program: a program only adds
      -- declarations under its own names and record shapes, which add
      -- candidates to the library's record and field lowering, never remove
      -- them. (A library that needs the program's shapes -- sol/lib/auth's
      -- generic record update -- fails alone and is never sliced.)
      establish :: IO (Bool, [STop])
      establish = do
        let shapes = computeLibShapes libPart
        alone <- try (withBufferedDiagnostics (compileScriptWith Editor.disabled SlicePrelude (Just shapes) "<libraries>" "" ptops [] libPart trusted >>= evaluate . force))
        case alone of
          Left e | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
          _ -> pure ()
        let ok = case alone of
              Right (_, held) -> not (any ("[hole]" `isPrefixOf`) held)
              Left (_ :: SomeException) -> False
            saved = (ok, if ok then shapes else [])
        trace ("libraries on their own: " ++ (if ok then "pass; verdict recorded" else "fail; checked per program interface"))
        recordCheckedLibraries digest opts saved
        pure saved
  -- SOL_TYPES / SOL_WIDTHS print inferred types: always the full program
  inspect <- mapM (envSwitch False) ["SOL_TYPES", "SOL_WIDTHS"]
  if mode == Just "0" || or inspect
    then full
    else do
      verdict0 <- if libEligible then checkedLibraries digest opts else pure Nothing
      verdict <- case verdict0 of
        Nothing | libEligible -> Just <$> establish
        other -> pure other
      -- libraries that only check inside a program (sol/lib/auth needs the
      -- app's record shape): verdict per program INTERFACE -- every user
      -- declaration except function bodies, plus every record shape the user
      -- part writes. Library code is spliced under its alias and can only be
      -- affected by the program through that global namespace and shape set,
      -- never by a function body. Recorded only after this very program
      -- compiled the libraries whole and passed.
      let aloneFailed = case verdict of Just (False, _) -> True; _ -> False
      ctxDigest <- if not aloneFailed then pure "" else do
        h <- Digest.hash (BL.toStrict (Bin.encode (digest, concatMap interfaceOf utops, M.keys (collectShapes [case t of TEval e -> TBind "" [] [] e; _ -> t | t <- utops]))))
        pure ("ctx-" ++ concatMap (\w -> let x = showHex w "" in if length x < 2 then '0' : x else x) (BS.unpack h))
      ctxVerdict <- if libEligible && aloneFailed then checkedLibraries ctxDigest opts else pure Nothing
      -- User type/sig/struct declarations can affect struct expansion.
      -- Recompute shapes in that context instead of reusing standalone ones.
      let stableShapeContext = all (\t -> case t of
            TBind {} -> True; TEval {} -> True; TUse {} -> True; TSkip -> True; _ -> False) utops
          cachedShapes = case (verdict, ctxVerdict) of
            (Just (True, sh), _) -> Just sh
            (_, Just (True, sh)) -> Just sh
            _ -> Nothing
          verified = case cachedShapes of Just _ -> True; Nothing -> False
          mShapes = if stableShapeContext || aloneFailed then cachedShapes else Nothing
          level = if verified then SliceAll else SlicePrelude
      when (nLib > 0) $ trace ("libraries " ++ (if verified then "verified: sliced" else "not verified: compiled whole"))
      r <- tryBufferedDiagnostics (compileScriptSession session Editor.disabled level mShapes path src ptops utops expanded trusted >>= evaluate . force)
      case r of
        -- typed-hole notes print type-variable names, which depend on the
        -- whole program's fresh-variable supply: a compile that has one is
        -- redone in full so the wording is the full pipeline's. Other notes
        -- (realtime escapes, the notypes pragma) name only user code.
        Right (prepared, held)
          | any ("[hole]" `isPrefixOf`) held -> trace "typed-hole note; full prelude" >> full
          | otherwise -> do
              mapM_ (hPutStrLn stderr) held
              when (libEligible && aloneFailed && isNothing ctxVerdict && not (null ctxDigest)) $ do
                trace "libraries checked in this program: verdict recorded for its declarations"
                recordCheckedLibraries ctxDigest opts (True, computeLibShapes expanded)
              pure prepared
        Left (e, held)
          | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
          -- A slice-induced failure (under-inclusion) looks like an unbound
          -- name or a missing operator/member target, and the full compile
          -- may SUCCEED: those escalate. A typed hole prints fresh-variable
          -- names, so it escalates too. A recognized whole-program error
          -- family (type/safety/sig-struct/precond/path/linearity) with no
          -- slice-sensitive marker is the USER's code failing identically
          -- in both compiles — only the fresh-variable NAMES differ from
          -- the full compile's, which an interactive user has no baseline
          -- to compare. Reprint the trial's diagnostics and skip the
          -- ~30 ms full compile (docs/2026-11-08-SOL-REPL-ERROR-PATH.md).
          | reprintableTrialError held ->
              trace ("sliced compile rejected (" ++ takeWhile (/= '\n') (show e)
                       ++ "); trial diagnostics printed") >> do
                mapM_ (hPutStrLn stderr) held
                throwIO e
          | otherwise -> trace ("sliced compile rejected (" ++ takeWhile (/= '\n') (show e) ++ "); full prelude") >> full

-- the error families compileScript itself raises, with a banner the
-- buffered diagnostics carry verbatim
trialErrorFamily :: [String] -> Bool
trialErrorFamily held =
  any (\b -> any (b `isPrefixOf`) held)
    [ "=== TYPE ERRORS ===",
      "=== SAFETY:",
      "=== SIG/STRUCT: ERRORS ===",
      "=== PRECONDITION: ERRORS ===",
      "=== PATH LITERALS: ERRORS ===",
      "=== LINEARITY: ERRORS ===",
      "=== EFFECTS: ERRORS ==="
    ]

-- the ways an INCOMPLETE slice can manifest (docs/2026-10-29-SOL-INCREMENTAL-PRELUDE.md):
-- a dropped prelude name is unbound or leaves an operator/member without a
-- target; an unknown constructor and an unexhaustive/mismatched case are
-- the constructor-facing spellings of the same. Typed holes print
-- fresh-variable names. Any of these escalate to the full compile.
sliceSensitive :: [String] -> Bool
sliceSensitive held =
  any
    (\m -> any (m `isInfixOf`) held)
    [ "unbound",
      "I can't find '",
      "unknown constructor",
      "unresolved",
      "no operator",
      "no instance",
      "not matched",
      "exhaustiv",
      "=== TYPED HOLES ==="
    ]

reprintableTrialError :: [String] -> Bool
reprintableTrialError held = trialErrorFamily held && not (sliceSensitive held)

-- A user declaration's part of the program interface: a function's name
-- (Left), nothing for a top-level eval or blank, the whole declaration
-- (Right) for types, signatures, shapes, structs, aliases and imports.
-- Record shapes written in bodies and evals are keyed separately.
interfaceOf :: STop -> [Either Name STop]
interfaceOf t = case t of
  TBind n _ _ _ -> [Left n]
  TEval _ -> []
  TSkip -> []
  _ -> [Right t]

data Slicing = SliceNone | SlicePrelude | SliceAll deriving (Eq)

-- Successful compiler output is pure data; transactions, actors, JIT state and
-- script arguments are deliberately created outside this cached boundary.
compileScript :: Slicing -> FilePath -> String -> [STop] -> [STop] -> [STop] -> S.Set Name -> IO Prepared
compileScript slicing = compileScriptWith Editor.disabled slicing Nothing

compileScriptWith :: Editor.Report -> Slicing -> Maybe [STop] -> FilePath -> String -> [STop] -> [STop] -> [STop] -> S.Set Name -> IO Prepared
compileScriptWith = compileScriptSession Nothing

compileScriptSession :: Maybe (IORef (Maybe CheckedDefinitions)) -> Editor.Report -> Slicing -> Maybe [STop] -> FilePath -> String -> [STop] -> [STop] -> [STop] -> S.Set Name -> IO Prepared
compileScriptSession session report slicing mLibShapes path src ptopsAll0 utops utopsX0' trusted = do
  noteRef <- newIORef []
  let note msg = modifyIORef' noteRef (msg :) >> diagnostic msg
  let sources=M.singleton path src
      own=bindAnchors path src utops
      -- (a name of the runtime's that the script defines is `Main.NAME` from here on)
      anchors=M.unions [own, M.mapKeys ("Main." ++) own, evalAnchors path src, statementAnchors path src]
      anchored=map (anchorMsg sources anchors)
      anchoredDiagnostics=map (SourceDiagnostic.renderSourceDiagnostic sources anchors)
  Editor.context report sources anchors
  -- `Rand = rnd.Rand.` where the target is an imported STRUCT: resolve the
  -- local alias by rewriting every `Rand` / `Rand.f` reference to the
  -- canonical spliced name, so field calls hit the flat globals and
  -- struct-literal call sites still monomorphize. (Targets that are types
  -- or constructors keep the existing TAlias behavior untouched.)
  let (ptopsAll, utopsCore) = resolveCoreBuiltins (M.keysSet halArities) ptopsAll0 utopsX0'
      utopsX1 = aliasStructRefs utopsCore
      -- a top-level definition JOINS the prelude's definition or signature of
      -- the same name (all clauses of one name are one function): it never
      -- replaces it. `writeNow` redefined was silently unused (the prelude
      -- clause matched first). Refused. (A runtime builtin the prelude only
      -- declares with a signature, such as `run`, is different: a user
      -- definition with its own signature replaces that one.)
      preludeBindNames = S.fromList [n | TBind n _ _ _ <- ptopsAll0]
      rootBinds = S.fromList [n | TBind n _ _ _ <- utops]
      shadowedPrelude = S.toList (S.intersection preludeBindNames rootBinds)
      -- Portable .fpr files keep the native primitive contract. Sol
      -- scripts can shadow signature-only runtime names such as read.
      called = S.fromList [n | t@TBind{} <- ptopsAll0, n <- topFree t, '.' `notElem` n]
      protected = if takeExtension path == ".fpr" then M.keysSet Native.builtinEnv else S.empty
      primitives = (protected `S.intersection` called) S.\\ preludeBindNames
      -- Bytes is a structure in the native prelude and an opaque VM type.
      structures = S.fromList ("Bytes" : [n | TStruct n _ _ <- ptopsAll0])
      msgs = [n ++ " is defined in the prelude; choose another name" | n <- shadowedPrelude]
        ++ [n ++ " is a builtin primitive, in every program; a program cannot define it again: choose another name"
           | n <- S.toList (rootBinds `S.intersection` primitives)]
        ++ ["constructor " ++ c ++ " has the name of the prelude's " ++ c ++ " structure; choose another name"
           | TType _ _ _ cs <- utops, (c,_) <- cs, S.member c structures]
  unless (null msgs) $ do
    Editor.legacy report "prelude-name" msgs
    diagnostic "=== NAMES: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) msgs
    exitFailure

  -- first-class paths (docs/2026-08-27-PATHS.md): the same surface rewrite the AOT
  -- pipeline runs -- @Shape.field literals validate against the merged
  -- program's declared shapes and desugar to {get,set,segs} records,
  -- bare @Shape to the flattened schema; sol file-path literals
  -- (lowercase / '/' roots) pass through untouched.
  let (pathErrs, utopsXP) = expandPathLits (solCosts utopsX1) (shapeTyTable utopsX1) (typeTyTable utopsX1) utopsX1
  unless (null pathErrs) $ do
    Editor.legacy report "path-literal" pathErrs
    diagnostic "=== PATH LITERALS: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) pathErrs
    exitFailure

  -- incremental prelude (Sol.Slice): the prelude declarations this program
  -- can name, found from the program AFTER alias/path expansion so names the
  -- path codecs introduce (wireAnd, WRec, ...) are demanded like any other
  let nLib = length utopsX0' - length utops
      (libX, userX) = splitAt nLib utopsXP
  (ptops, libKept) <-
    if slicing == SliceNone then pure (ptopsAll, libX) else do
      mode <- lookupEnv "SOL_INCREMENTAL"
      -- SliceAll: verified libraries are sliced together with the prelude,
      -- from the user's own program; otherwise libraries are seeds too
      let body = if slicing == SliceAll then ptopsAll ++ libX else ptopsAll
          -- Library code sliced with the prelude reaches prelude code by
          -- name only, but its operators resolve to struct members after
          -- slicing (`t + "y"` is String.+): seed the operator structs, or a
          -- library adding strings ran into "unknown symbol: String.+"
          seeds = if slicing == SliceAll then mentions userX <> S.fromList ["String", "List", "Numeric", "Int"] else mentions utopsXP
          ks = sliceIndices seeds (S.fromList (injectedNames ++ builtinNames)) body
          np = length ptopsAll
          pk = [t | (i, t) <- zip [0 ..] ptopsAll, S.member i ks]
          lk = if slicing == SliceAll then [t | (i, t) <- zip [np ..] libX, S.member i ks] else libX
      when (mode == Just "trace") $
        hPutStrLn stderr ("[sol incremental] prelude " ++ show (length pk) ++ "/" ++ show np ++ " declarations"
          ++ (if slicing == SliceAll then ", libraries " ++ show (length lk) ++ "/" ++ show (length libX) else ""))
      when (mode == Just "names") $
        hPutStrLn stderr ("[sol incremental] " ++ unwords [n | t <- pk ++ lk, n <- case t of { TBind n _ _ _ -> [n]; TStruct n _ _ -> [n]; TSigDef n _ -> [n]; _ -> [] }])
      pure (pk, lk)
  let utopsX0 = libKept ++ userX
      -- record shape ids of the WHOLE libraries, in first-appearance order,
      -- so a sliced library leaves every later shape's id unchanged
      libShapes = case mLibShapes of
        Just sh -> sh
        Nothing -> orderedShapes (collectShapes (snd (expandStructs (sigTable (ptopsAll ++ utopsXP)) libX)))

  -- sigs / structs / (s : Sig) params — now including the PRELUDE stdlib
  -- structs (Numeric/Str/List): conformance-check, expand structs to flat
  -- globals + first-class records, TYPECHECK (HM + rows) which also
  -- resolves arith operators by operand type, then monomorphize
  let sigs = sigTable (ptops ++ utopsX0)
      structs = structTable (ptops ++ utopsX0)
      refined = refinedTable (ptops ++ utopsX0)
      ctorRefs = refinedCtors refined (ptops ++ utopsX0)
      (perrs, ptopsExp0) = expandRefined refined ctorRefs <$> expandStructs sigs ptops
      (structErrs1, topsExp0) = expandRefined refined ctorRefs <$> expandStructs sigs utopsX0
  unless (null (perrs ++ structErrs1)) $ do
    Editor.legacy report "sig-struct" (perrs ++ structErrs1)
    diagnostic "=== SIG/STRUCT: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) (perrs ++ structErrs1)
    exitFailure

  rootTrusted <- if take 1 path `elem` ["", "<"] then pure False else trustedLibraryChecker >>= ($ path)
  let trustedForEffects = trusted <> S.fromList [n | TBind n _ _ _ <- ptopsExp0]
      -- a trust-listed script's own names are trusted too
      rootNames = S.fromList [m | TBind m _ _ _ <- topsExp0]
      isTrustedForEffects n = S.member n trustedForEffects || (rootTrusted && S.member n rootNames)
      -- the script's own functions have their contracts inferred; a library's must declare them
      userNames = rootFunctions utopsCore
  plain <- plainNames utops
  let effRes = checkEffectsIn solImpurePrimitives (EffectEnv isTrustedForEffects (`S.notMember` userNames) plain (`M.lookup` solPrimitiveClasses) (`M.lookup` solPrimitiveLabels)) (map evalForSafety (ptopsExp0 ++ topsExp0))
      -- the pass always runs for a script: `| pure` / `IO` contracts need no
      -- feature, and the feature boundary is checked per file inside it
      effectsUsed = True
      effErrs = if effectsUsed then effectDiagnostics effRes else []
  unless (null effErrs) $ do
    Editor.diagnostics report "effects" effErrs
    diagnostic "=== EFFECTS: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) (anchoredDiagnostics effErrs)
    exitFailure
  tracing <- Hal.isTracingEnabled
  let ptopsExp = if effectsUsed then lowerEffectsTraced tracing effRes False ptopsExp0 else ptopsExp0
      topsExp = if effectsUsed then lowerEffectsTraced tracing effRes True topsExp0 else topsExp0

  let contracts = preTable (ptopsExp ++ topsExp)
      contractErrors = refinedErrors refined (ptops ++ utopsX0) ++ validatePre contracts ++ validatePreUses contracts (ptopsExp ++ topsExp)
  unless (null contractErrors) $ do
    Editor.legacy report "precondition" contractErrors
    diagnostic "=== PRECONDITION: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) (anchored contractErrors)
    exitFailure
  ownNames <- readIORef moduleNames
  let shown n = M.findWithDefault (shownName n) (plainName n) ownNames
      (preNotes, checkedTops) = applyPreconds contracts (preInts (ptopsExp ++ topsExp)) {piShown = shown} (ptopsExp ++ topsExp)
      refused = refusals ChecksAtRunTime preNotes
  unless (null refused) $ do
    Editor.legacy report "precondition" refused
    diagnostic "=== PRECONDITION: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) (anchored refused)
    exitFailure

  -- gradual boundary: `# sol:notypes` in a file header opts the run out
  -- of the checker (the MVU view DSL's heterogeneous node records need a
  -- Node ADT to type — a gen_view design decision, tracked in README)
  envNoTypes <- envSwitch False "SOL_NOTYPES"
  typedCore <- envSwitch True "SOL_TYPED_CORE"
  let pragmaNoTypes = any ("sol:notypes" `isPrefixOf`) (map (dropWhile (`elem` "# \t")) (take 20 (lines src)))
      noTypes = envNoTypes || pragmaNoTypes
      -- Give each script execution block one identity before inference (T3)
      -- so checked evidence owns every `>` / `>!` / `x = >` statement.
      -- The incremental REPL session keeps TEval until T9.
      (inferInput, preEvalNames) = case session of
        Nothing -> immediateMain (takeExtension path == ".fpr") (numberEvals checkedTops)
        Just _ -> (checkedTops, [])
  when pragmaNoTypes $ note "[sol] types: skipped (# sol:notypes pragma)"
  -- The VM has no cost model, so a bound here is only a comment. Saying so
  -- beats a reader taking it for a checked one
  -- (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, G4).
  let unchecked = [n ++ " (" ++ intercalate ", " kinds ++ ")"
                  | TSig n _ pres <- utops, let kinds = [k | Just ('$' : k, _) <- pres, k `elem` ["work", "alloc", "live", "size"]], not (null kinds)]
  unless (null unchecked) $
    note ("warning: bounds not checked by Sol: " ++ intercalate ", " unchecked ++ "; compile natively to check them (fpr check on a .fpr file)")
  showTypes <- envSwitch False "SOL_TYPES"
  candidateRef <- newIORef Nothing
  (combined, linsigs, uses, typedPayload) <-
    if noTypes
      then pure (inferInput, [], noUses, Nothing) -- ops stay Int prims; debugging only
      else do
        previous <- maybe (pure Nothing) readIORef session
        -- Diagnose a misspelled root type before inference treats it as
        -- an opaque type and blames a later argument.
        places <- readIORef modulePlaces
        checkUnknownTypes report path src utops [(m, ((place ++ ".") ++)) | (m, place) <- M.toList places] utopsX1 checkedTops ptopsAll
        -- Floats are F64 as native has them (docs/2026-11-27-SOL-F64.md);
        -- mixing Int and F64 is a type error, in scripts and the REPL alike.
        let (result, candidate, reused) = case session of
              Nothing | typedCore -> (inferChecked (Namespace ("sol:" ++ path)) sigs structs inferInput, Nothing, 0)
              Nothing -> (inferResult sigs structs inferInput, Nothing, 0)
              Just _ -> inferSession previous sigs structs inferInput
            terrs0=inferenceDiagnostics result
            notes0=inferenceNotes result
            holes0=inferenceHoles result
            inferredLinSigs=inferenceLinearity result
            rewritten0=inferenceTops result
        writeIORef candidateRef candidate
        traceSession <- (== Just "trace") <$> lookupEnv "SOL_REPL_INCREMENTAL"
        when (traceSession && not (isNothing session)) $ do
          let total = S.size (S.fromList [n | TBind n _ _ _ <- inferInput])
          hPutStrLn stderr ("[sol repl-check] reused " ++ show reused ++ "/" ++ show total ++ " definitions; evals rechecked")
        (terrs, notes, holes, rewritten) <- phase "typecheck" $ pure (terrs0, notes0, holes0, map plainFloatOps rewritten0)
        let preludeNames = trusted <> S.fromList [n | TBind n _ _ _ <- ptopsExp]
            protocol = S.fromList [n | TBind n _ _ _ <- ptopsExp] <>
              S.fromList [n | key <- S.toList trusted, Just n <- [stripPrefix "$actor:" key]]
            safety = checkActorSafety protocol (M.keysSet solBuiltins) preludeNames (map evalForSafety (ptopsExp ++ topsExp)) notes
            serrs = safetyDiagnostics safety
            ssug = safetySuggestions safety
            userNames = S.fromList [n | TBind n _ _ _ <- topsExp]
        Editor.inferredTypes report terrs notes
        unless (null terrs) $ do
          Editor.diagnostics report "type-error" terrs
          diagnostic "=== TYPE ERRORS ==="
          mapM_ (diagnostic . ("  * " ++)) (anchoredDiagnostics terrs)
          mapM_ diagnostic (oldHandleNote terrs)
          exitFailure
        -- non-fatal inference findings (a definition named toString, 25 Dec
        -- 2026; refutable block lets in 0.18): said, and in the editor's
        -- report with their severity
        Editor.diagnostics report "reserved-name" (inferenceWarnings result)
        mapM_ (diagnostic . ("warning: " ++)) (anchoredDiagnostics (inferenceWarnings result))
        let namedHoles = [(n, t) | (n, t) <- holes, not (null n)]
        unless (null namedHoles) $ do
          Editor.legacy report "typed-hole" ["got into a typed hole, ?" ++ n ++ " : " ++ t | (n,t) <- namedHoles]
          diagnostic "=== TYPED HOLES ==="
          mapM_ (\(n, t) -> diagnostic ("  * got into a typed hole, ?" ++ n ++ " : " ++ t)) namedHoles
          exitFailure
        mapM_ (\(_, t) -> note ("[hole] ?? (runtime trap) : " ++ t)) [h | h@(n, _) <- holes, null n]
        -- the safe/unsafe line, HostedBytecode profile: same checker,
        -- same rules as the AOT path (SOL_NO_SAFETY=1 for transition)
        noSafety <- envSwitch False "SOL_NO_SAFETY"
        unless (noSafety || null serrs) $ do
          Editor.diagnostics report "safety" serrs
          diagnostic "=== SAFETY: the safe/unsafe line ==="
          mapM_ (diagnostic . ("  * " ++)) (anchoredDiagnostics serrs)
          sug <- envSwitch False "FPR_UNSAFE_SUGGEST"
          when sug $ mapM_ (diagnostic . ("SUGGEST " ++)) ssug
          exitFailure
        -- T2/T4: prepare checked evidence behind SOL_TYPED_CORE=1
        typedPayload <-
          if isNothing session && typedCore
            then case prepareChecked result of
              Left why -> do
                diagnostic "=== TYPED CORE: ERRORS ==="
                diagnostic ("  * " ++ why)
                exitFailure
              Right plans -> do
                let declines = checkedDeclines plans
                unless (null declines) $ verbose ("[sol typed-core] deferred plans: " ++ show (length declines))
                pure (Just (result, plans))
            else pure Nothing

        when showTypes $ do
          diagnostic "=== INFERRED TYPES ==="
          forM_ [nt | nt@(n, _) <- notes, S.member n userNames] $ \(n, t) ->
            diagnostic ("  " ++ n ++ " : " ++ t)
        Editor.types report notes
        pure (rewritten, inferredLinSigs, inferenceUses result, typedPayload)

  let preMainRoot = [n | n <- ["main"], null preEvalNames, any (\t -> case t of TBind m [] _ _ -> m == n; _ -> False) combined]
      preRunRoots = S.fromList (preEvalNames ++ preMainRoot)
  (structErrs2, allX, specSource) <- phaseIO "specialize" $ case typedPayload of
    Just (_, plans) -> case specializeCheckedSourceFor preRunRoots plans of
      Left errs -> pure (errs, [], Nothing)
      Right src' -> do
        tops' <- evaluate (force (specializedTops src'))
        pure ([], tops', Just src')
    Nothing -> do
      let (errs, topsSpec) = specialize sigs structs combined
      (errs', tops') <- evaluate (force (errs, erasePSig topsSpec))
      pure (errs', tops', Nothing)
  unless (null structErrs2) $ do
    Editor.legacy report "sig-struct" structErrs2
    diagnostic "=== SIG/STRUCT: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) structErrs2
    exitFailure
  showWidths <- envSwitch False "SOL_WIDTHS"
  when showWidths $ do
    diagnostic "=== NUMERIC WIDTHS (advisory) ==="
    mapM_ diagnostic (widthReport allX)

  -- Scripts already numbered statements before inference; REPL numbers here.
  let (tops, evalNames) = case session of
        Nothing -> (allX, preEvalNames)
        Just _ -> numberEvals allX
  -- each `>` statement is its own transaction, so it may not act on the
  -- world outside it; `>!` statements may (docs/2026-11-26-SOL-PROGRESSIVE-COMMITS.md)
  -- a script with no statements runs a zero-arg `main` as its one statement (runList below)
  let mainRoot = [n | n <- ["main"], null evalNames, any (\t -> case t of TBind m [] _ _ -> m == n; _ -> False) tops]
      escapes = transactionalEscapes tops (evalNames ++ mainRoot)
  let resultErrs = resultDuplicateErrors tops (statementResults' tops) ++ resultOrderErrors tops (statementResults' tops)
  unless (null resultErrs) $ do
    Editor.legacy report "statements" resultErrs
    diagnostic "=== STATEMENTS: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) resultErrs
    exitFailure
  unless (null escapes) $ do
    let msgs = [statementLabel r ++ " is a transaction but reaches immediate operation(s) "
                 ++ intercalate ", " ns ++ ": write it `>!` (immediate, never retried), or use the transactional twins"
               | (r, ns) <- escapes]
    Editor.legacy report "statements" msgs
    diagnostic "=== STATEMENTS: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) msgs
    exitFailure

  -- Use the shared checker's explicit, inferred and primitive ownership
  -- signatures in the same priority order as the native frontend, on the same
  -- program: the one inference typed, before structures are specialized. The
  -- REPL's statements are typed under the names they had before they were numbered.
  let typed = maybe combined (const (fst (numberEvals combined))) session
      renamed = maybe M.empty (const (statementNames combined)) session
      inferred = M.fromList linsigs
      li0 = buildLinInfo typed
      -- Named results are checked at Stmt.result. Unnamed statements
      -- and a script's implicit main have no consumer after they return.
      keptSlots = S.fromList (M.elems (statementResults' typed))
      -- A portable entry with a Unit parameter runs on native as well.
      exits = if null (filter (/= immediateMainName) evalNames) && takeExtension path == ".fpr" then ["main"] else mainRoot
      discarded = exits ++ [n | (i,n) <- zip [0..] evalNames, S.notMember i keptSlots]
      li = li0 {liDiscarded = S.fromList discarded,
                liSigs = liSigs li0 `M.union` inferred
                          `M.union` M.mapKeys (renamed M.!) (inferred `M.intersection` renamed)
                          `M.union` builtinLinShapesFor solBuiltins (liOwners li0),
                liUses = maybe uses (const (underNames renamed uses)) session}
      -- Sol's prelude writes `print` in terms of `write`. Here it is the built-in that
      -- it is natively, whose message says what is wrong with rendering an owner. A
      -- script cannot define a `print` of its own (`print` is a name of the prelude).
      linearity = checkLinearity li [t | t <- typed, case t of TBind "print" _ _ _ -> False; _ -> True]
      lerrs = linearityDiagnostics linearity
  unless (null lerrs) $ do
    Editor.diagnostics report "linearity" lerrs
    diagnostic "=== LINEARITY: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) (anchoredDiagnostics lerrs)
    exitFailure

  -- Library verdicts must cover layout/lowering and bytecode as well as
  -- inference: context-dependent record updates can fail only here.
  (cons, shapes) <- phase "layout" $ pure (collectCons tops, collectShapes (shapeSeed ptopsAll ++ libShapes ++ tops))
  -- The shared frontend stores UTF-8 bytes; the VM uses Chars.
  noSpec <- envSwitch False "FPR_NO_SPEC"
  let runRoots = S.fromList (evalNames ++ mainRoot)
  (prog, checked) <- phase "lower" $ case specSource of
    Just src' -> case lowerTypedSolWithSigs (not noSpec) runRoots halArities cons shapes src' of
      Right p -> pure p
      Left why -> do
        diagnostic "=== TYPED CORE: ERRORS ==="
        diagnostic ("  * " ++ why)
        exitFailure
    Nothing ->
      pure (decodeProgStrings (fst (runState (compileTop tops >>= liftFixWith (M.keysSet solBuiltins)) (DEnv 0 cons shapes [] [] M.empty mempty))), M.empty)
  let specialized = case specSource of
        Just _ -> prog
        Nothing -> if noSpec then prog else specializeFunctions "sol" halArities prog
  bprog <- phase "bytecode" $ pure (compileProg halArities specialized)

  -- `>` statements run in file order. A script with no statements runs a
  -- zero-arity `main` instead (plain FPRISC-style files); one that has
  -- statements names main in a statement if it wants it run.
  let runList
        | null evalNames = case M.lookup "main" bprog of
            Just fn | fnArity fn == 0 -> ["main"]
            _ -> []
        | otherwise = evalNames -- a script with statements runs exactly those
  notes <- readIORef noteRef
  -- Ship only what the run can reach. The whole prelude is compiled into
  -- every program, but a one-liner touches a handful of it; the compile
  -- cache decodes whatever is stored, so unreachable prelude code was the
  -- dominant warm-start cost (docs/2026-10-29-SOL-STARTUP-ANALYSIS.md).
  let live = reachableFns bprog runList
      shake m = M.restrictKeys m live
  let prepared = Prepared cons shapes (shake specialized) (shake bprog) runList (projectBinderSigs (shake checked)) (reverse notes) (constructorDisplay tops cons)
  -- Lowering/bytecode can fail lazily. Publish a checked interface only after
  -- every compiler phase succeeds; execution and transactions are never cached.
  case session of
    Nothing -> pure prepared
    Just ref -> do
      complete <- evaluate (force prepared)
      readIORef candidateRef >>= evaluate . force >>= writeIORef ref
      pure complete

-- the mutations section of the inspection reports: what each statement
-- reaches, by class
mutationSection :: [STop] -> [STop] -> String
mutationSection allTs userTs = formatMutationReport (`M.lookup` solPrimitiveClasses) userTs helpers entries
  where (helpers, _, entries) = inspectionBlocks allTs userTs

-- All inspections use the same statement inventory as the VM, including
-- result-producing blocks. Only the reports that label main need a fallback.
inspectionBlocks :: [STop] -> [STop] -> ([STop], [(Name, SExpr)], [(String, SExpr)])
inspectionBlocks allTs userTs = (helpers, blocks, entries)
  where
    (numbered, runs) = numberEvals userTs
    blocks = [(n, e) | TBind n [] [] e <- numbered, n `elem` runs]
    entries = [(statementLabel n, e) | (n, e) <- blocks]
      ++ take 1 [("main", SVar "main") | null runs, TBind "main" [] [] _ <- userTs]
    -- a later statement reads a committed result; its producer is not run again
    helpers = [t | t <- allTs, not (resultBinding t)]
    resultBinding = \case
      TBind _ [] [] e | Just _ <- resultBody e -> True
      _ -> False

-- Conservative set of impure Sol primitives for `| pure` checking.
solImpurePrimitives :: S.Set Name
solImpurePrimitives =
  impureViewPrimitives
    `S.union` immediateOperations
    `S.union` S.fromList
      [ "open", "readAll", "writeAll", "close", "args", "read", "write",
        "Try.readPath", "fileReadIfPresent", "Sys.env", "Try.ls", "Try.stat", "Try.exists", "Try.lstat",
        "Try.statKind", "Try.walk", "Try.tempDir", "Try.tempFile", "Try.sh",
        "sh", "shStatus", "shq", "print", "log", "logTo", "input", "sleepMs",
        "fuelPreempts", "readPath", "readPathOr", "writePath", "mkdirp", "rm",
        "rmdir", "moveText", "mv", "ls", "stat", "exists", "isDir", "isLink",
        "tempDir", "tempFile", "NativeGit.afterCommit", "NativeGit.query",
        "NativeGit.headLater", "NativeGit.tagAt", "NativeGit.pushLater",
        "NativeArchive.afterCommit", "Host.snapshot", "Proc.later", "Proc.query",
        "Proc.queryWith", "Proc.queryReplayable", "Proc.afterCommit", "timeNow", "use", "run",
        "View.serve", "View.liveApp", "Env.get", "Env.all",
        "Fs.cwd", "Fs.home", "Fs.tempDir", "Script.exit", "Script.args",
        "Script.name", "IO.print", "IO.eprint", "IO.readAll", "Defer.run", "Plan.record",
        "Sys.uptimeMs", "Plan.openTrace", "Plan.noteTrace", "Plan.finishTrace", "Env.switch", "Http.get", "Http.head", "Fs.copyNew", "Fs.renameNew", "Proc.runUndoable"
      ]

-- Names reachable from the run roots through static calls, tail calls and
-- globals-as-values. HCall targets are HAL symbols, not program functions.
reachableFns :: BProg -> [Name] -> S.Set Name
reachableFns bprog = go S.empty
  where
    go seen [] = seen
    go seen (n : rest)
      | S.member n seen = go seen rest
      | otherwise = case M.lookup n bprog of
          Nothing -> go seen rest
          Just fn -> go (S.insert n seen) (concatMap refs (toList (fnCode fn)) ++ rest)
    refs (Call _ g _) = [g]
    refs (TailCall g _) = [g]
    refs (MkPap _ g) = [g]
    refs _ = []

-- ---- one-shot evaluation: `sol -e <expr> [args]` ---------------------------

runEval :: String -> [String] -> IO ()
runEval expr scriptArgs = do
  configured <- maybe "guarded" id <$> lookupEnv "SOL_RETRY_POLICY"
  retryPolicy <- case parseRetryPolicy configured of
    Right policy -> pure policy
    Left why -> diagnostic why >> exitFailure >> pure GuardedRetry
  let trimEnd = reverse . dropWhile isSpace . reverse
      trimmed = trimEnd (dropWhile isSpace expr)
      withDot = if null trimmed || last trimmed == '.' then trimmed else trimmed ++ "."
      wrapped = "> " ++ withDot ++ "\n"
      hasEntry ts = any (\t -> case t of TEval _ -> True; TBind "main" [] _ _ -> True; _ -> False) ts
  (src, utops) <- case parse program "<eval>" expr of
    Right ts | hasEntry ts -> pure (expr, ts)
    _ -> case parse program "<eval>" wrapped of
      Right ts -> pure (wrapped, ts)
      Left e -> diagnostic (errorBundlePretty e) >> exitFailure >> pure ("", [])
  base <- getCurrentDirectory
  seenRef <- newIORef M.empty
  trustRef <- newIORef S.empty
  stampsRef <- newIORef []
  isTrusted <- unsafeInterleaveIO (phaseIO "library-paths" trustedLibraryChecker)
  expanded <- expandUses 8 "" isTrusted trustRef seenRef stampsRef ".sol" base utops
  trusted <- readIORef trustRef
  ptops <- preludeTops
  prepared <- compilePrepared "<eval>" src ptops utops expanded trusted
  let Prepared cons shapes prog bprog runList sigs _ display = prepared
  VM.installDisplay shapes display
  jitOn <- envSwitch True "SOL_JIT"
  initialJit <- if jitOn then initJIT else pure Nothing
  jc <- traverse (withBinderSigs sigs) initialJit
  tmp <- getTemporaryDirectory
  now <- getPOSIXTime
  let shapeNames = M.fromList [(tid, fields) | (fields, tid) <- M.toList shapes]
      consTV = M.map (\(t, v, _) -> (t, v)) cons
      dataFile = tmp ++ "/sol-eval-" ++ show (floor (now * 1000000) :: Integer) ++ ".soldata"
  journalFile <- runJournalPath "sol-eval"
  rt <- newRtCounts
  recoverScriptJournals "sol-eval"
  r <- try (runTxLoop retryPolicy base scriptArgs dataFile journalFile consTV shapeNames bprog prog jc cons runList rt 0) :: IO (Either IOException ())
  case r of
    Right () -> pure ()
    Left e -> do
      let msg = if isUserError e then ioeGetErrorString e else show e
      hPutStrLn stderr (if "*** SOL PANIC" `isPrefixOf` msg then msg else "*** SOL PANIC: " ++ msg ++ " ***")
      exitFailure
