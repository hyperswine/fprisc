{-# LANGUAGE LambdaCase, ScopedTypeVariables #-}

-- Main.hs — `sol script.sol`
--
-- Pipeline (front half reused verbatim from the FPRISC compiler):
--   prelude + script --> parse --> linearity check --> desugar --> lambda
--   lift --> BYTECODE (instead of RISC-V asm) --> Sol VM
--
-- The whole run is one transaction: reads snapshot host files, writes are
-- buffered, and at exit we lock / validate / commit / unlock. A validation
-- failure retries only when the external-effect policy permits — see Txn.hs.

module Sol.Main where

import qualified Compiler.Editor as Editor
import Mono (specializeFunctions)
import Sol.Cache (Prepared (..), ImportStamp, cached, cachedPrelude, checkedLibraries, recordCheckedLibraries, sourceDigest)
import Sol.Cache (phase, phaseIO)
import Control.DeepSeq (force)
import Sol.Diagnostic (diagnostic, tryBufferedDiagnostics, verbose, withBufferedDiagnostics)
import qualified Sol.ScriptIO as ScriptIO
import Sol.Bytecode
import Control.Exception (AsyncException (UserInterrupt), Handler (..), IOException, SomeAsyncException, SomeException, fromException, bracket, catch, catches, finally, onException, throwIO, try, evaluate)
import Control.Monad (forM, forM_, unless, when)
import Control.Monad.State.Strict (runState)
import Data.IORef
import Data.Maybe (isJust, isNothing)
import Data.Char (isSpace)
import Data.List (intercalate, isInfixOf, isPrefixOf, nub, stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Foldable (toList)
import System.IO.Unsafe (unsafeInterleaveIO)
import Sol.Lang
import Frontend.Parser (immediateMarker, statementResult)
import qualified Frontend.Traverse as Traverse
import qualified Sol.Serial as Serial
import Sol.Mod (resolveModuleParsedWith, parseCachedSource)
import Sol.Preamble (halArities, prelude)
import Struct (erasePSig, expandStructs, sigTable, specialize, structTable)
import Safety (checkSafety, safetyDiagnostics, safetySuggestions, trustedLibraryChecker)
import Precond (applyPreconds, expandRefined, preInts, preTable, refinedErrors, refinedTable, refusals, validatePre, validatePreUses)
import Sol.Infer (inferResult, inferSession, builtinNames, solBuiltins)
import Infer.Session (CheckedDefinitions)
import Sol.Slice (injectedNames, mentions, orderedShapes, shapeSeed, sliceIndices)
import qualified Sol.Digest as Digest
import qualified Data.Binary as Bin
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Numeric (showHex)
import Infer.Result
import qualified Diagnostic.Render as SourceDiagnostic
import Infer (builtinLinShapes, builtinLinShapesFor)
import Sol.Width (widthReport)
import Sol.HandJIT (JitCtx, initJIT)
import System.Environment (getArgs, lookupEnv)
import GHC.IO.Encoding (setLocaleEncoding)
import System.IO (hSetEncoding, mkTextEncoding)
import System.Exit (ExitCode (..), exitFailure, exitSuccess, exitWith)
import System.IO (hFlush, hGetLine, hIsTerminalDevice, hPutStr, hPutStrLn, stderr, stdin, stdout)
import System.IO.Error (ioeGetErrorString, isUserError)
import System.Directory (getCurrentDirectory, getTemporaryDirectory)
import Data.Time.Clock.POSIX (getPOSIXTime)
import qualified System.Console.Haskeline as HL
import System.FilePath (dropExtension, takeDirectory, takeExtension, (</>))
import Text.Megaparsec (errorBundlePretty, parse)
import Sol.Txn
import qualified Sol.Gpu as Gpu
import Sol.VM hiding ()
import qualified Sol.VM as VM

maxRetries :: Int
maxRetries = 12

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
    ["--version"] -> putStrLn "Sol 0.18.0-dev (scripting API 1)"
    ["state"] -> maintainState False
    ["recover"] -> maintainState True
    ("--repl" : rest) -> runRepl rest
    ("-e" : expr : rest) -> runEval expr rest
    ("--eval" : expr : rest) -> runEval expr rest
    _ -> runFile as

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
    go enabled flags (arg:rest)
      | "--" `isPrefixOf` arg = go enabled (arg:flags) rest
      | otherwise = (enabled,reverse flags ++ (arg:rest),arg)

runFileWith :: Editor.Report -> Bool -> [String] -> IO ()
runFileWith report editor as = do
  configured <- maybe "guarded" id <$> lookupEnv "SOL_RETRY_POLICY"
  (dumpAsm, retryPolicy, path, scriptArgs) <- case parseRetryPolicy configured >>= \policy -> parseSolArgs False policy as of
    Right options -> pure options
    Left why -> diagnostic why >> exitFailure >> pure (False, GuardedRetry, "", [])
  prepared <- phase "startup" $ do
    src <- phase "source" (readFile path >>= evaluate . force)
    Editor.source report path src
    utops <- phase "parse" $ do
      parsed <- parseCachedSource path src
      case parsed of
        Left err -> Editor.problem report "parse" err Nothing >> diagnostic err >> exitFailure >> pure []
        Right (_, tops) -> pure tops
    seenRef <- newIORef M.empty
    trustRef <- newIORef S.empty
    stampsRef <- newIORef []
    -- Only canonicalize the approved library paths that match an imported
    -- module's filename, and defer until `use` actually runs.
    isTrusted <- unsafeInterleaveIO (phaseIO "library-paths" trustedLibraryChecker)
    expanded <- phase "imports" $ expandUsesWith report 8 "" isTrusted trustRef seenRef stampsRef (takeExtension path) (takeDirectory path) utops
    stamps <- reverse <$> readIORef stampsRef
    if editor then do
      trusted <- readIORef trustRef
      ptops <- preludeTops
      compileScriptWith report SliceNone Nothing path src ptops utops expanded trusted
    else cached path src prelude stamps $ do
      trusted <- readIORef trustRef
      ptops <- phase "prelude-parse" preludeTops
      compilePrepared path src ptops utops expanded trusted
  when editor exitSuccess
  let Prepared cons shapes prog bprog runList _ = prepared
  -- user constructors only (the builtins have their own spellings in render),
  -- by their BASE name: `L.O.Some` prints as `Some`
  writeIORef VM.conNames
    [ ((t, v, ar), reverse (takeWhile (/= '.') (reverse c)))
    | (c, (t, v, ar)) <- M.toList cons, M.notMember c builtinCons ]
  when dumpAsm $ do
    forM_ (M.toList bprog) $ \(n, fn) -> putStrLn (disasm n fn)

  when (null runList && not dumpAsm) $
    verbose "[sol] note: no `> expr.` statements and no main; nothing to run"

  -- JIT: one native tier per process (hand-rolled x86-64 / A64, no
  -- LLVM); the compile cache survives STM retries.  SOL_JIT=0 disables
  -- it (the interpreter handles everything); any other value, including
  -- the historical "hand", selects it.
  jitFlag <- lookupEnv "SOL_JIT"
  jc <- case jitFlag of
    Just "0" -> pure Nothing
    _ -> phaseIO "jit-init" initJIT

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
    r <- try (phase "execute" $ endLinksOnAbort $ runTxLoop retryPolicy (takeDirectory path) scriptArgs dataFile journalFile consTV shapeNames bprog prog jc cons runList rt 0) :: IO (Either IOException ())
    case r of
      Right () -> pure ()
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

parseSolArgs :: Bool -> RetryPolicy -> [String] -> Either String (Bool, RetryPolicy, FilePath, [String])
parseSolArgs asm policy ("--asm":rest) = parseSolArgs True policy rest
parseSolArgs asm policy ("--":path:rest) = Right (asm,policy,path,rest)
parseSolArgs asm _ (flag:rest) | "--retry-policy=" `isPrefixOf` flag =
  parseRetryPolicy (drop (length "--retry-policy=") flag) >>= \policy -> parseSolArgs asm policy rest
parseSolArgs asm policy (path:rest)
  | not ("-" `isPrefixOf` path) = Right (asm,policy,path,rest)
  | otherwise = Left ("unknown Sol option " ++ path ++ "; " ++ solUsage)
parseSolArgs _ _ _ = Left solUsage

solUsage :: String
solUsage = "usage: sol [--asm] [--retry-policy=guarded|legacy] <script.sol> [args] | -e <expr> [args] | --repl [args]"

solHelp :: String
solHelp = unlines
  [ solUsage
  , "       sol --help | --version | state | recover"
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
  cacheOff <- (== Just "0") <$> lookupEnv "SOL_CACHE"
  noSafety <- (== Just "1") <$> lookupEnv "SOL_NO_SAFETY"
  envNoTypes <- (== Just "1") <$> lookupEnv "SOL_NOTYPES"
  options <- mapM lookupEnv ["SOL_NOTYPES", "SOL_NO_SAFETY", "FPR_HOME", "FPR_PATH", "FPR_NO_SPEC"]
  let pragmaNoTypes = any ("sol:notypes" `isPrefixOf`) (map (dropWhile (`elem` "# \t")) (take 20 (lines src)))
      libEligible = nLib > 0 && not cacheOff && libMode /= Just "0" && mode /= Just "0" && not noSafety && not envNoTypes && not pragmaNoTypes
  digest <- if not libEligible then pure "" else do
    h <- Digest.hash (BL.toStrict (Bin.encode (libPart, S.toList trusted)))
    pure (concatMap (\w -> let x = showHex w "" in if length x < 2 then '0' : x else x) (BS.unpack h))
  let opts = map (maybe "" id) options
      full = compileScript SliceNone path src ptops utops expanded trusted
      computeLibShapes :: [STop] -> [STop]
      computeLibShapes ctxTops =
        let (_, libX) = expandPathLits (shapeTyTable libPart) (typeTyTable libPart) (aliasStructRefs libPart)
            (_, ctxX) = expandPathLits (shapeTyTable ctxTops) (typeTyTable ctxTops) (aliasStructRefs ctxTops)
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
  inspect <- mapM lookupEnv ["SOL_TYPES", "SOL_WIDTHS"]
  if mode == Just "0" || Just "1" `elem` inspect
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
      "=== LINEARITY: ERRORS ==="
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
      anchors=M.union (bindAnchors path src utops) (evalAnchors path src)
      anchored=map (anchorMsg sources anchors)
      anchoredDiagnostics=map (SourceDiagnostic.renderSourceDiagnostic sources anchors)
  Editor.context report sources anchors
  -- `Rand = rnd.Rand.` where the target is an imported STRUCT: resolve the
  -- local alias by rewriting every `Rand` / `Rand.f` reference to the
  -- canonical spliced name, so field calls hit the flat globals and
  -- struct-literal call sites still monomorphize. (Targets that are types
  -- or constructors keep the existing TAlias behavior untouched.)
  let (ptopsAll, utopsCore) = resolveCoreBuiltins ptopsAll0 utopsX0'
      utopsX1 = aliasStructRefs utopsCore
      -- a top-level definition JOINS the prelude's definition or signature of
      -- the same name (all clauses of one name are one function): it never
      -- replaces it. `writeNow` redefined was silently unused (the prelude
      -- clause matched first). Refused. (A runtime builtin the prelude only
      -- declares with a signature, such as `run`, is different: a user
      -- definition with its own signature replaces that one.)
      preludeBindNames = S.fromList [n | TBind n _ _ _ <- ptopsAll0]
      shadowedPrelude = S.toList (S.intersection preludeBindNames (S.fromList [n | TBind n _ _ _ <- utops]))
  unless (null shadowedPrelude) $ do
    let msgs = [n ++ " is defined by the Sol prelude; a definition of the same name joins the prelude's instead of replacing it -- rename yours"
               | n <- shadowedPrelude]
    Editor.legacy report "prelude-name" msgs
    diagnostic "=== NAMES: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) msgs
    exitFailure

  -- first-class paths (docs/2026-08-27-PATHS.md): the same surface rewrite the AOT
  -- pipeline runs -- @Shape.field literals validate against the merged
  -- program's declared shapes and desugar to {get,set,segs} records,
  -- bare @Shape to the flattened schema; sol file-path literals
  -- (lowercase / '/' roots) pass through untouched.
  let (pathErrs, utopsXP) = expandPathLits (shapeTyTable utopsX1) (typeTyTable utopsX1) utopsX1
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
          -- slicing (`t + "y"` is Str.+): seed the operator structs, or a
          -- library adding strings ran into "unknown symbol: Str.+"
          seeds = if slicing == SliceAll then mentions userX <> S.fromList ["Str", "List", "Numeric", "Int"] else mentions utopsXP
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
      (perrs, ptopsExp) = expandRefined refined <$> expandStructs sigs ptops
      (structErrs1, topsExp) = expandRefined refined <$> expandStructs sigs utopsX0
  unless (null (perrs ++ structErrs1)) $ do
    Editor.legacy report "sig-struct" (perrs ++ structErrs1)
    diagnostic "=== SIG/STRUCT: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) (perrs ++ structErrs1)
    exitFailure

  let contracts = preTable (ptopsExp ++ topsExp)
      contractErrors = refinedErrors refined (ptops ++ utopsX0) ++ validatePre contracts ++ validatePreUses contracts (ptopsExp ++ topsExp)
  unless (null contractErrors) $ do
    Editor.legacy report "precondition" contractErrors
    diagnostic "=== PRECONDITION: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) (anchored contractErrors)
    exitFailure
  let (preNotes, checkedTops) = applyPreconds contracts (preInts (ptopsExp ++ topsExp)) (ptopsExp ++ topsExp)
      refused = refusals preNotes
  unless (null refused) $ do
    Editor.legacy report "precondition" refused
    diagnostic "=== PRECONDITION: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) refused
    exitFailure

  -- gradual boundary: `# sol:notypes` in a file header opts the run out
  -- of the checker (the MVU view DSL's heterogeneous node records need a
  -- Node ADT to type — a gen_view design decision, tracked in README)
  envNoTypes <- (== Just "1") <$> lookupEnv "SOL_NOTYPES"
  let pragmaNoTypes = any ("sol:notypes" `isPrefixOf`) (map (dropWhile (`elem` "# \t")) (take 20 (lines src)))
      noTypes = envNoTypes || pragmaNoTypes
  when pragmaNoTypes $ note "[sol] types: skipped (# sol:notypes pragma)"
  showTypes <- (== Just "1") <$> lookupEnv "SOL_TYPES"
  candidateRef <- newIORef Nothing
  (combined, linsigs) <-
    if noTypes
      then pure (checkedTops, []) -- ops stay Int prims; debugging only
      else do
        previous <- maybe (pure Nothing) readIORef session
        -- Floats are F64 as native has them (docs/2026-11-27-SOL-F64.md);
        -- mixing Int and F64 is a type error, in scripts and the REPL alike.
        let (result, candidate, reused) = case session of
              Nothing -> (inferResult sigs structs checkedTops, Nothing, 0)
              Just _ -> inferSession previous sigs structs checkedTops
            terrs0=inferenceDiagnostics result
            notes0=inferenceNotes result
            holes0=inferenceHoles result
            inferredLinSigs=inferenceLinearity result
            rewritten0=inferenceTops result
        writeIORef candidateRef candidate
        traceSession <- (== Just "trace") <$> lookupEnv "SOL_REPL_INCREMENTAL"
        when (traceSession && not (isNothing session)) $ do
          let total = S.size (S.fromList [n | TBind n _ _ _ <- checkedTops])
          hPutStrLn stderr ("[sol repl-check] reused " ++ show reused ++ "/" ++ show total ++ " definitions; evals rechecked")
        (terrs, notes, holes, rewritten) <- phase "typecheck" $ pure (terrs0, notes0, holes0, map plainFloatOps rewritten0)
        let preludeNames = trusted <> S.fromList [n | TBind n _ _ _ <- ptopsExp]
            safety = checkSafety preludeNames (map evalForSafety (ptopsExp ++ topsExp)) notes
            serrs = safetyDiagnostics safety
            ssug = safetySuggestions safety
            userNames = S.fromList [n | TBind n _ _ _ <- topsExp]
        unless (null terrs) $ do
          Editor.diagnostics report "type-error" terrs
          diagnostic "=== TYPE ERRORS ==="
          mapM_ (diagnostic . ("  * " ++)) (anchoredDiagnostics terrs)
          exitFailure
        let namedHoles = [(n, t) | (n, t) <- holes, not (null n)]
        unless (null namedHoles) $ do
          Editor.legacy report "typed-hole" ["got into a typed hole, ?" ++ n ++ " : " ++ t | (n,t) <- namedHoles]
          diagnostic "=== TYPED HOLES ==="
          mapM_ (\(n, t) -> diagnostic ("  * got into a typed hole, ?" ++ n ++ " : " ++ t)) namedHoles
          exitFailure
        mapM_ (\(_, t) -> note ("[hole] ?? (runtime trap) : " ++ t)) [h | h@(n, _) <- holes, null n]
        -- the safe/unsafe line, HostedBytecode profile: same checker,
        -- same rules as the AOT path (SOL_NO_SAFETY=1 for transition)
        noSafety <- (== Just "1") <$> lookupEnv "SOL_NO_SAFETY"
        unless (noSafety || null serrs) $ do
          Editor.diagnostics report "safety" serrs
          diagnostic "=== SAFETY: the safe/unsafe line ==="
          mapM_ (diagnostic . ("  * " ++)) (anchoredDiagnostics serrs)
          sug <- lookupEnv "FPR_UNSAFE_SUGGEST"
          when (sug == Just "1") $ mapM_ (diagnostic . ("SUGGEST " ++)) ssug
          exitFailure
        when showTypes $ do
          diagnostic "=== INFERRED TYPES ==="
          forM_ [nt | nt@(n, _) <- notes, S.member n userNames] $ \(n, t) ->
            diagnostic ("  " ++ n ++ " : " ++ t)
        Editor.types report notes
        pure (rewritten, inferredLinSigs)

  (structErrs2, topsSpec) <- phase "specialize" $ pure (specialize sigs structs combined)
  let allX = erasePSig topsSpec
  showWidths <- (== Just "1") <$> lookupEnv "SOL_WIDTHS"
  when showWidths $ do
    diagnostic "=== NUMERIC WIDTHS (advisory) ==="
    mapM_ diagnostic (widthReport allX)
  unless (null structErrs2) $ do
    Editor.legacy report "sig-struct" structErrs2
    diagnostic "=== SIG/STRUCT: ERRORS ==="
    mapM_ (diagnostic . ("  * " ++)) structErrs2
    exitFailure

  -- `> expr.` becomes an anonymous zero-arg binding, run in file order
  -- (prelude has no evals, so numbering over the combined list is identical)
  let (tops, evalNames) = numberEvals allX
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
  -- signatures in the same priority order as the native frontend.
  let li0 = buildLinInfo tops
      li = li0 {liSigs = liSigs li0 `M.union` M.fromList linsigs
                          `M.union` builtinLinShapes (liLinTys li0)
                          `M.union` builtinLinShapesFor solBuiltins (liLinTys li0)}
      linearity = checkLinearity li tops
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
  prog <- phase "lower" $ pure (decodeProgStrings (fst (runState (compileTop tops >>= liftFix) (DEnv 0 cons shapes [] [] M.empty))))
  noSpec <- (== Just "1") <$> lookupEnv "FPR_NO_SPEC"
  let specialized = if noSpec then prog else specializeFunctions "sol" halArities M.empty prog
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
  let prepared = Prepared cons shapes (shake specialized) (shake bprog) runList (reverse notes)
  -- Lowering/bytecode can fail lazily. Publish a checked interface only after
  -- every compiler phase succeeds; execution and transactions are never cached.
  case session of
    Nothing -> pure prepared
    Just ref -> do
      complete <- evaluate (force prepared)
      readIORef candidateRef >>= evaluate . force >>= writeIORef ref
      pure complete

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
    txCfgRetryNoun :: String
  }

runTxAttempts :: TxAttemptConfig -> Int -> IO ()
runTxAttempts cfg attempt = bracket newTx txCleanup $ \tx -> do
  txSetRetryPolicy tx (txCfgRetryPolicy cfg)
  txSetSagaJournal tx (txCfgJournalFile cfg)
  fuel <- newIORef fuelQuantum
  preempts <- newIORef 0
  gpu <- txCfgInitGpu cfg
  tabFlag <- lookupEnv "SOL_TABLE"
  tab <- if tabFlag == Just "0" then pure Nothing else Just <$> newIORef M.empty
  actors <- VM.newActorRuntime
  requestedExit <- newIORef (Nothing :: Maybe Int)
  pendingResults <- newIORef []
  let env = VMEnv (txCfgBase cfg) (txCfgDataFile cfg) (txCfgConsTV cfg) (txCfgShapeNames cfg) (txCfgBProg cfg) (txCfgCore cfg) (txCfgJit cfg) gpu tab (mkHal (txCfgCons cfg) (txCfgScriptArgs cfg) tx preempts (txCfgRt cfg)) fuel preempts tx actors
      cleanup = VM.shutdownActorRuntime actors
  res <- (do
    (forM_ (txCfgTopNames cfg) $ \n -> do
      v <- execFn env n []
      -- An auto-run `main` that answers an Int ends the run with it as the
      -- exit status, as a native program's main does (std/test's `run`
      -- answers 0 or 1), through the same path as Script.exit.
      when (n == "main") $ case v of
        VInt k | k > 0 && k <= 255 -> throwIO (ScriptIO.ScriptExit (fromInteger k))
        _ -> pure ()
      forM_ (statementIndex n) $ \i -> modifyIORef' pendingResults ((i, v) :)) `catch` \(ScriptIO.ScriptExit code) -> writeIORef requestedExit (Just code)
    when (txCfgDumpTabStats cfg) $ do
      statsFlag <- lookupEnv "SOL_TABLE_STATS"
      when (statsFlag == Just "1") $ VM.dumpTabStats env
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
          else phaseIO "transaction-commit" (commit tx (txCfgJournalFile cfg))) `onException` (cleanup `finally` rollbackSaga tx)
  case res of
    Committed n ncmd sfail efail -> do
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
        kinds <- rtReport (txCfgRt cfg)
        diagnostic ("[sol] NOT atomic overall: " ++ show total
                    ++ " realtime escape(s) — " ++ intercalate ", " kinds)
      -- `log` lines mean what they say happened: only a run whose every
      -- effect reached its goal state emits them, once, after the commit
      logs <- txTakeLogs tx
      if sfail || efail
        then do
          unless (null logs) $ diagnostic ("[sol] " ++ show (length logs) ++ " log line(s) withheld: the commit did not complete")
          when (txCfgExitOnFailure cfg) exitFailure
        else do
          -- a statement's result exists once its statement has committed
          readIORef pendingResults >>= mapM_ (uncurry recordStatementResult)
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
      rollbackSaga tx `finally` txCleanup tx
      unless (null unsafe) $ do
        diagnostic ("[sol] conflict on " ++ show stale ++ "; guarded retry refused after immediate external effects: " ++ intercalate ", " unsafe)
        diagnostic "[sol] partial external execution may have occurred; buffered file effects were discarded. Mark only known repeatable work with Script.replayable/Proc.queryReplayable, or explicitly select --retry-policy=legacy."
        when (txCfgExitOnFailure cfg) exitFailure
      when (null unsafe) $ retry stale
  where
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
runTxLoop retryPolicy base scriptArgs dataFile journalFile consTV shapeNames bprog core jc cons topNames _ attempt =
  forM_ topNames $ \n -> do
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
        txCfgRetryNoun = if length topNames > 1 then "statement" else ""
      } attempt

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
  let Prepared cons shapes prog bprog runList _ = prepared
  writeIORef VM.conNames
    [ ((t, v, ar), reverse (takeWhile (/= '.') (reverse c)))
    | (c, (t, v, ar)) <- M.toList cons, M.notMember c builtinCons ]
  jitFlag <- lookupEnv "SOL_JIT"
  jc <- case jitFlag of
    Just "0" -> pure Nothing
    _ -> initJIT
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

-- ---- the REPL: one command, one transaction -------------------------------
-- docs/2026-10-29-SOL-REPL-DESIGN.md. The session is a growing source text:
-- each command recompiles the accumulated program (in memory; the module
-- disk cache is bypassed) and executes ONLY its own evals in a fresh
-- transaction. Definitions persist because they stay in the program —
-- checked purity means they carry no state needing transactional
-- protection. Effects, handles and actors die with their command. Guarded
-- retry only, at command granularity: a clean conflict re-runs the
-- command; a conflict after realtime escapes is reported, never replayed;
-- a panic or Ctrl-C aborts the command's transaction and returns to the
-- prompt. Sessions cannot redefine a name (the accumulated program is the
-- environment; redefinition would need incremental compilation). Each
-- command compiles against only the prelude declarations the session names
-- (docs/2026-10-29-SOL-INCREMENTAL-PRELUDE.md); the prelude is parsed once.

replMaxAttempts :: Int
replMaxAttempts = 12

runRepl :: [String] -> IO ()
runRepl scriptArgs = do
  tty <- hIsTerminalDevice stdin
  base <- getCurrentDirectory
  rt <- newRtCounts
  jitFlag <- lookupEnv "SOL_JIT"
  jc <- case jitFlag of
    Just "0" -> pure Nothing
    _ -> initJIT
  gpu <- Gpu.initGPU
  ptops <- preludeTops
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
    putStrLn "Sol 0.18.0-dev (scripting API 1) — one command, one transaction. Ctrl-D exits."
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
    loop tty acc accepted buffer evalsDone defined = do
      rd <-
        if tty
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
          when tty (putStrLn "")
          exitWith ExitSuccess
        ReplCancel -> loop tty acc accepted "" evalsDone defined
        ReplInput line
          | all isSpace line && null buffer -> loop tty acc accepted buffer evalsDone defined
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
                          loop tty acc accepted "" evalsDone defined
                        else loop tty acc accepted buffer' evalsDone defined
                  | otherwise -> do
                      hPutStr stderr (errorBundlePretty e)
                      hPutStrLn stderr "[repl] input rejected"
                      loop tty acc accepted "" evalsDone defined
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
                      loop tty acc accepted "" evalsDone defined
                    else do
                      r <- try (runReplCommand base scriptArgs dataFile journalFile
                                  ptops isTrusted seenRef trustRef rt jc gpu session
                                  trial tops evalsDone)
                      case r of
                        Left (_ :: ExitCode) ->
                          -- compile rejected the line: its diagnostics are
                          -- printed; the accumulated source stays as it was
                          loop tty acc accepted "" evalsDone defined
                        Right evals' -> do
                          when (isJust msettings) $
                            writeIORef accRef trial >> writeIORef definedRef (S.union defined cmdNames)
                          loop tty trial tops "" evals' (S.union defined cmdNames)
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
runReplCommand :: FilePath -> [String] -> FilePath -> FilePath -> [STop] -> (FilePath -> IO Bool)
               -> IORef (M.Map FilePath String) -> IORef (S.Set FilePath) -> RtCounts
               -> Maybe JitCtx -> Maybe Gpu.GpuCtx -> Maybe (IORef (Maybe CheckedDefinitions)) -> String -> [STop] -> Int -> IO Int
runReplCommand base scriptArgs dataFile journalFile ptops isTrusted seenRef trustRef rt jc gpu session trial tops evalsDone = do
  -- every command recompiles the whole session text, so its imports are
  -- spliced afresh: a module-dedup table left over from the previous
  -- command made every earlier `use` alias onto a copy that was no longer
  -- spliced (J.f unbound from the second command on)
  writeIORef seenRef M.empty
  writeIORef trustRef S.empty
  stampsRef <- newIORef []
  expanded <- expandUses 8 "" isTrusted trustRef seenRef stampsRef ".sol" base tops
  trusted <- readIORef trustRef
  prepared <- compilePreparedSession session "<repl>" trial ptops tops expanded trusted
  let Prepared cons shapes prog bprog runList _ = prepared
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
      (replExecCommit base scriptArgs dataFile journalFile consTV shapeNames
         bprog prog jc gpu cons newRuns rt (0 :: Int)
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
      txCfgRetryNoun = "command"
    } attempt

numberEvals :: [STop] -> ([STop], [Name])
numberEvals tops = (map fst numbered, [n | (_, Just n) <- numbered])
  where
    numbered = go (0 :: Int) tops
    go _ [] = []
    -- `>! e.` (see Frontend.Parser.evalDecl): an immediate statement. The
    -- flag travels in the name, so the cached Prepared needs no new field.
    go i (TEval (SBlock (SBind m [] _ : rest) fin) : more)
      | m == immediateMarker =
          let n = "topnow__" ++ show i
              body = if null rest then fin else SBlock rest fin
           in (TBind n [] [] body, Just n) : go (i + 1) more
    go i (TEval e : rest) =
      let n = "top__" ++ show i
       in (TBind n [] [] e, Just n) : go (i + 1) rest
    -- `x = > e.` (Frontend.Parser.resultDecl): statement i runs `e`; `x`
    -- reads statement i's committed result through its slot
    go i (TBind x [] [] r : more)
      | Just (p, e) <- resultBody r =
          let (sname, body) = case e of
                SBlock (SBind m [] _ : rest) fin | m == immediateMarker ->
                  ("topnow__" ++ show i, if null rest then fin else SBlock rest fin)
                _ -> ("top__" ++ show i, e)
              slot = SApp (SApp (SVar statementResult) (SInt (fromIntegral i))) (SLam [p] e)
           in (TBind sname [] [] body, Just sname) : (TBind x [] [] slot, Nothing) : go (i + 1) more
    go i (t : rest) = (t, Nothing) : go i rest

-- the body of a `x = > e.` definition: its thunk parameter and statement
resultBody :: SExpr -> Maybe (Name, SExpr)
resultBody r = case unmarkS r of
  SApp f (SLam [p] e) | SApp g _ <- unmarkS f, SVar h <- unmarkS g, h == statementResult -> Just (p, e)
  _ -> Nothing
  where
    unmarkS (SMark _ x) = unmarkS x
    unmarkS x = x

-- the statement results a program defines: name -> statement index
statementResults' :: [STop] -> M.Map Name Int
statementResults' tops = M.fromList
  [ (x, i) | TBind x [] [] r <- tops, Just _ <- [resultBody r]
  , SApp f _ <- [r], SApp _ (SInt k) <- [f], let i = fromIntegral k, i >= 0 ]

-- Discipline for statement results: only a statement may read one, and only
-- a statement after the one that binds it. A definition that read one would
-- stop being a pure function of its arguments.
resultOrderErrors :: [STop] -> M.Map Name Int -> [String]
resultOrderErrors tops results =
  [ "`" ++ d ++ "` reads statement result `" ++ x ++ "`: only a statement may read one (pass it as an argument)"
  | t@(TBind d _ _ _) <- tops, statementIndex d == Nothing, not (d `M.member` results)
  , x <- topFree t, x `M.member` results ]
  ++
  [ statementLabel d ++ " reads `" ++ x ++ "`, which statement " ++ show (j + 1) ++ " binds: a statement may read only results bound before it"
  | t@(TBind d _ _ _) <- tops, Just k <- [statementIndex d]
  , x <- topFree t, Just j <- [M.lookup x results], j >= k ]

-- A statement result is one value: a second `x = > e.` (or any other
-- definition of `x`) would otherwise read as another clause of `x`, the first
-- one silently winning while the second statement still runs.
resultDuplicateErrors :: [STop] -> M.Map Name Int -> [String]
resultDuplicateErrors tops results =
  [ "statement result `" ++ x ++ "` is bound " ++ show n ++ " times: a result name may be bound once"
  | x <- M.keys results
  , let n = length [() | TBind d _ _ _ <- tops, d == x], n > 1 ]

-- the names a definition refers to that it does not bind itself
topFree :: STop -> [Name]
topFree (TBind _ ps gs e) =
  let bound = S.fromList (concatMap Traverse.patVars ps ++ concat [Traverse.patVars p | GPat p _ <- gs])
   in nub [v | v <- concatMap Traverse.sFree (e : guardExprs gs), not (v `S.member` bound)]
topFree t = nub (topVars t)

-- the index of a numbered statement
statementIndex :: Name -> Maybe Int
statementIndex n = case (stripPrefix "top__" n, stripPrefix "topnow__" n) of
  (Just k, _) -> Just (read k)
  (_, Just k) -> Just (read k)
  _ -> Nothing

-- a `>!` statement's entry name (numberEvals)
isImmediateStatement :: Name -> Bool
isImmediateStatement = isPrefixOf "topnow__"

-- Every operation that acts on the world outside the statement's
-- transaction: the prelude's five Now wrappers and the HAL primitives that
-- go through markEscape / guardImmediate / direct / fileImmediate (Sol.Hal).
-- A transactional `>` statement may not reach any of them; a `>!` may.
immediateOperations :: S.Set Name
immediateOperations = S.fromList (realtimeNames ++
  [ "Env.set", "Env.unset", "Fs.copyNow", "Fs.copyPublishNow", "Fs.renameNow", "IO.readLine"
  , "Stream.stdin", "Stream.openRead", "Stream.openWrite", "Stream.readChunk", "Stream.readLine"
  , "Stream.readCsv", "Stream.writeChunk", "Sha256.stream", "Http.request", "Http.download"
  , "Proc.runNow", "Proc.streamNow", "Proc.inheritNow", "Proc.pipeline", "Proc.start"
  , "NativeGit.push", "NativeGit.commitNow"
  , "Serial.open", "Serial.write", "Serial.read", "Serial.expect", "Serial.close"
  , "Child.open", "Child.write", "Child.read", "Child.expect", "Child.wait", "Child.kill"
  -- the IO constructors behind the Now wrappers: `write p (NowSet s)` is writeNow
  , "Now", "NowSet", "NowAdd", "NowSh", "NowLine" ])

-- For each transactional statement (and a zero-arg `main` run as one), the
-- immediate operations it can reach through top-level references. A
-- statement that reaches one must be written `>!`; the check runs before
-- anything executes, so no statement of a refused script has run.
transactionalEscapes :: [STop] -> [Name] -> [(Name, [Name])]
transactionalEscapes tops roots =
  [ (r, found) | r <- roots, not (isImmediateStatement r)
  , let found = S.toList (S.intersection immediateOperations (reach r)), not (null found) ]
  where
    refs = M.fromListWith (++) ([(n, topVars t) | t@(TBind n _ _ _) <- tops] ++ [(n, topVars t) | t@(TStruct n _ _) <- tops])
    -- the Now wrappers are leaves: reaching one is the use; so is a statement
    -- result, which reads a committed value and does not run its statement
    results = statementResults' tops
    reach r = grow (S.singleton r) [r]
    grow seen [] = seen
    grow seen (n : rest)
      | n `S.member` immediateOperations || n `M.member` results = grow seen rest
      | otherwise =
          let next = [m | m <- M.findWithDefault [] n refs, not (m `S.member` seen)]
           in grow (foldr S.insert seen next) (next ++ rest)

-- "statement 3 (`>`)" for a diagnostic
statementLabel :: Name -> String
statementLabel n
  | Just k <- stripPrefix "top__" n = "statement " ++ show ((read k :: Int) + 1) ++ " (`>`)"
  | Just k <- stripPrefix "topnow__" n = "statement " ++ show ((read k :: Int) + 1) ++ " (`>!`)"
  | otherwise = "`" ++ n ++ "` (run as a transactional statement)"

-- ---- compile-time module import ---------------------------------------------
-- Recognize `m = use "name#hash".` at top level: resolve + hash-verify the
-- module, recursively expand ITS uses, rename every top-level definition
-- under the alias, and splice the result in front of the user tops.
--
-- DEDUP BY CONTENT HASH: two imports of the same module (directly, or
-- nested at any depth) splice ONCE. `seen` maps module hash -> the FINAL
-- fully-prefixed name of the canonical splice; later aliases just rewrite
-- their qualified references onto it. This is what keeps one type ONE type:
-- a PT built by a library's internal logic import unifies with the app's
-- own logic import because they are literally the same declarations.
expandUses :: Int -> String -> (FilePath -> IO Bool) -> IORef (S.Set Name) -> IORef (M.Map String String) -> IORef [ImportStamp] -> String -> FilePath -> [STop] -> IO [STop]
expandUses = expandUsesWith Editor.disabled

expandUsesWith :: Editor.Report -> Int -> String -> (FilePath -> IO Bool) -> IORef (S.Set Name) -> IORef (M.Map String String) -> IORef [ImportStamp] -> String -> FilePath -> [STop] -> IO [STop]
expandUsesWith report 0 _ _ _ _ _ _ _ _ = Editor.problem report "import" "Module nesting too deep" Nothing >> diagnostic "[sol] use: module nesting too deep" >> exitFailure >> pure []
expandUsesWith report depth prefix isTrusted trustRef seenRef stampsRef impExt baseDir tops = do
  let aliases = [(mn, spec) | TUse mn spec <- tops]
  pairs <- forM aliases $ \(mn, spec) -> do
    srcRef <- newIORef ""
    let record file body = do
          writeIORef srcRef body
          case report of
            Nothing -> pure ()
            Just _ -> do
              Editor.source report file body
              parsed <- parseCachedSource file body
              case parsed of
                Right (_, ts) -> Editor.context report M.empty (M.mapKeys (\n -> prefix ++ mn ++ "." ++ n) (bindAnchors file body ts))
                Left _ -> pure ()
    r <- resolveModuleParsedWith record impExt baseDir spec
    case r of
      Left e -> Editor.problem report "import" e Nothing >> diagnostic e >> exitFailure >> pure ([], (mn, mn))
      Right (mpath, h, pinned, mtops0) -> do
        approved <- isTrusted mpath
        msrc <- readIORef srcRef
        stamp <- sourceDigest msrc
        modifyIORef' stampsRef ((prefix ++ mn, mpath, stamp, approved) :)
        when approved $ modifyIORef trustRef (<> S.fromList
          ([prefix ++ mn ++ "." ++ n | TBind n _ _ _ <- mtops0]
           ++ [prefix ++ mn ++ "." ++ n ++ "." ++ f | TStruct n _ fs <- mtops0, (f, _) <- fs]))
        unless pinned $
          verbose ("[sol] use (compile): " ++ spec ++ " resolves to " ++ spec ++ "#" ++ h ++ " (pin this)")
        seen <- readIORef seenRef
        case M.lookup h seen of
          Just finalName -> do
            -- already spliced somewhere: alias onto the canonical copy
            let localName =
                  if prefix `isPrefixOf` finalName
                    then drop (length prefix) finalName
                    else finalName
            pure ([], (mn, localName))
          Nothing -> do
            modifyIORef' seenRef (M.insert h (prefix ++ mn))
            mtops1 <- expandUsesWith report (depth - 1) (prefix ++ mn ++ ".") isTrusted trustRef seenRef stampsRef (takeExtension mpath) (takeDirectory mpath) mtops0
            let defs = [t | t <- mtops1, notEval t]
                own = topNames defs
                -- an .fpr module's references to Core builtins it does not
                -- define stay builtin (resolveCoreBuiltins, Sol.Lang)
                marks = if takeExtension mpath == ".fpr" then coreBuiltinMarks own else M.empty
                rn = M.union (M.fromList [(n, mn ++ "." ++ n) | n <- own]) marks
            pure (renameTops rn defs, (mn, mn))
  let aliasMap = M.fromList (map snd pairs)
  pure (concatMap fst pairs ++ qualifyUses aliasMap tops)
  where
    notEval TEval {} = False
    notEval _ = True

-- rewrite references through `Local = target.` aliases whose target the
-- merged program DEFINES: structs (the original case), and -- for the
-- .fpr sketch tier -- types, constructors and values re-exported from a
-- spliced module (`MQuit = MV.MQuit.`, `STick = MV.STick.`).  Renames
-- expressions, PATTERNS (a case arm `ETick -> ...` is a PCon), and sig
-- types; alias chains resolve transitively (bounded).  Alias names are
-- capitalized by grammar, locals lowercase, so shadowing cannot occur.
aliasStructRefs :: [STop] -> [STop]
aliasStructRefs tops
  | M.null amap = tops
  | otherwise = map top tops
  where
    structNames = S.fromList [n | TStruct n _ _ <- tops]
    defined = S.union structNames (S.fromList (topNames tops))
    amap = M.fromList [(t, tgt) | TAlias t tgt <- tops, S.member tgt defined]
    ren = renFuel (8 :: Int)
    renFuel 0 v = v
    renFuel fuel v = case M.lookup v amap of
      Just tgt -> renFuel (fuel - 1) tgt
      Nothing -> case break (== '.') v of
        (h, '.' : rest) | Just tgt <- M.lookup h amap -> renFuel (fuel - 1) (tgt ++ "." ++ rest)
        _ -> v
    rp = \case
      PCon c ps -> PCon (ren c) (map rp ps)
      PTup ps -> PTup (map rp ps)
      o -> o
    rt = \case
      TCon n as -> TCon (ren n) (map rt as)
      TTup ts -> TTup (map rt ts)
      TArrT a b -> TArrT (rt a) (rt b)
      o -> o
    re bs = transformEP (\_ e -> case e of SVar v -> SVar (ren v); _ -> e) rp bs
    top = \case
      TBind n ps g b ->
        let (bs, g') = renGuards re rp (S.fromList (concatMap patVars ps)) g
         in TBind n (map rp ps) g' (re bs b)
      TEval e -> TEval (re S.empty e)
      TStruct n sigs fs -> TStruct n sigs [(f, re S.empty e) | (f, e) <- fs]
      TSig n (ps, r) pcs -> TSig n (map rt ps, rt r) pcs
      other -> other

-- ---- realtime escape reporting --------------------------------------------

realtimeNames :: [Name]
realtimeNames = ["readNow", "writeNow", "appendNow", "shNow", "readLineNow"]

rtWhy :: Name -> String
rtWhy "readNow" = "re-reads the disk, not snapshotted, not validated at commit (transactional: readPath)"
rtWhy "writeNow" = "hits the disk before commit and survives a rollback (transactional: writePath)"
rtWhy "appendNow" = "appends before commit and survives a rollback (transactional: writePath)"
rtWhy "shNow" = "streams a command live; guarded retry stops on a later conflict (deferred: shq)"
rtWhy "readLineNow" = "reads stdin now; guarded retry stops on a later conflict (snapshot: input)"
rtWhy n = n

-- Count realtime uses in code this run can actually REACH.
--
-- Reachability matters because `use` splices a whole module in: a library
-- with one realtime helper would otherwise make every importer report an
-- escape it never performs, and a warning you learn to ignore is worse than
-- no warning. Roots are the `>` statements plus a zero-arg `main`; from
-- there we follow references. The five prelude wrappers that DEFINE the
-- escapes are not themselves counted as uses.
scanRealtime :: [STop] -> M.Map Name Int
scanRealtime tops =
  M.filterWithKey (\k _ -> k `elem` realtimeNames) $
    M.fromListWith (+) [(n, 1 :: Int) | (owner, n) <- uses, owner `S.member` live]
  where
    -- name -> body references, for every binding
    refs = M.fromListWith (++) [(n, topVars t) | t@(TBind n _ _ _) <- tops]
    structRefs = M.fromListWith (++) [(n, topVars t) | t@(TStruct n _ _) <- tops]
    allRefs = M.unionWith (++) refs structRefs
    rootNames = concat [topVars t | t@(TEval _) <- tops] ++ ["main"]
    live = S.insert "<eval>" (grow (S.fromList rootNames) rootNames)
    grow seen [] = seen
    grow seen (n : rest) =
      let next = [m | m <- M.findWithDefault [] n allRefs, not (m `S.member` seen)]
       in grow (foldr S.insert seen next) (next ++ rest)
    -- (enclosing binding, referenced name); `> ...` bodies are always live
    uses =
      [("<eval>", n) | t@(TEval _) <- tops, n <- topVars t]
        ++ [ (owner, n)
             | t <- tops,
               Just owner <- [ownerOf t],
               not (owner `elem` realtimeNames),
               n <- topVars t
           ]
    ownerOf (TBind n _ _ _) = Just n
    ownerOf (TStruct n _ _) = Just n
    ownerOf _ = Nothing

topVars :: STop -> [Name]
topVars (TBind _ _ gs e) = concatMap exprVars (e : guardExprs gs)
topVars (TEval e) = exprVars e
topVars (TStruct _ _ fs) = concatMap (exprVars . snd) fs
topVars _ = []

exprVars :: SExpr -> [Name]
exprVars = go
  where
    go (SMark _ e) = go e
    go (SVar n) = [n]
    go (SApp a b) = go a ++ go b
    go (SLam _ b) = go b
    go (SBlock ss b) = concatMap stmt ss ++ go b
    go (SCase s alts) = go s ++ concatMap (go . snd) alts
    go (SBin _ a b) = go a ++ go b
    go (SProj e _) = go e
    go (SRec fs) = concatMap (go . snd) fs
    go (SUpd e fs) = go e ++ concatMap (go . snd) fs
    go (STup es) = concatMap go es
    go (SList es) = concatMap go es
    go (SStrI segs) = concat [go e | SegExpr e <- segs]
    go _ = []
    stmt (SBind _ _ e) = go e
    stmt (SBindPat _ e) = go e

-- Incremental REPL command parsing (formerly Sol.Main)
appendCommand :: Int -> [STop] -> [STop] -> [STop]
appendCommand offset accepted = (accepted ++) . map shiftTop
  where
    shift = transformE (\_ -> \case SMark n e -> SMark (offset+n) e; e -> e) S.empty
    shiftTop = \case
      TBind n ps gs e -> TBind n ps (map (mapGuardE shift) gs) (shift e)
      TEval e -> TEval (shift e)
      TStruct n ss fs -> TStruct n ss [(f,shift e) | (f,e) <- fs]
      TSig n ty pre -> TSig n ty [fmap (\(v,e) -> (v,shift e)) p | p <- pre]
      t -> t

-- F64/F32 operator sites resolve to F64.+ ... (native's float prims); Sol's
-- VM runs floats with its ordinary operators, so they lower to those
plainFloatOps :: STop -> STop
plainFloatOps t = case t of
  TBind n ps g b -> TBind n ps [case x of GBool e -> GBool (fe e); GPat p e -> GPat p (fe e) | x <- g] (fe b)
  TEval e -> TEval (fe e)
  TStruct n sigs fs -> TStruct n sigs [(f, fe e) | (f, e) <- fs]
  other -> other
  where
    fe = Traverse.transformE (\_ e -> case e of
      SBin op a b | Just o <- floatOp op -> SBin o a b
      _ -> e) S.empty
    floatOp op = case break (== '.') op of
      (w, '.' : o) | w `elem` ["F64", "F32"], o `elem` ["+", "-", "*", "/", "<", "<=", ">", ">=", "==", "!="] -> Just o
      _ -> Nothing

