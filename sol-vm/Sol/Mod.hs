{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Mod.hs — the FILE module system (Modula-style: units of distribution
-- and isolation). Not to be confused with ML-style modules — signatures
-- and structures — which live in Struct.hs/Infer.hs and are units of
-- interface and dispatch. See README "Two kinds of module".
--
-- Every .sol file IS a file module, addressed by content:
--
--     mymod = use "mymod#4f2a...".
--
-- The hash is the hash of the AST the file parses to — whitespace and
-- comments don't change a module's identity, code does. This is the
-- content-addressed `name#hash` module discipline in miniature: a pinned
-- hash can never silently resolve to different code. `use "mymod"`
-- (unpinned) resolves, prints the hash so you can pin it, and proceeds.
--
-- `run mod x` executes the module in a SEPARATE PROCESS (a fresh `sol`
-- invocation on the resolved file), writes `str x` to its stdin, and
-- captures its stdout as a String. The child is its own transaction: its
-- file commits are atomic and independent — a sub-transaction that commits
-- on child exit, before the parent's own commit. The hash is re-verified
-- at run time, so the code that runs is exactly the code that was pinned.

module Sol.Mod where

import Control.Monad (filterM)
import Data.Bits (xor)
import Data.Char (ord)
import Data.List (foldl', isPrefixOf, isSuffixOf, partition)
import Home (fprHome, inAliases, inHome, inPackages, underHome)
import Diagnostic.Suggest (closestModule)
import Blake3 (PinForm (..), moduleHashHex, pinForm, showModuleHash)
import Modules (legacyPinMessage)
import Frontend.Parser (programWith)
import Frontend.ProjectProfile (featuresTag, projectFeatures)
import Frontend.Traverse (identityTops)
import Sol.Lang (STop)
import Sol.Txn (childCommitMarker, ProcessSpec(..), RetryPolicy, retryPolicyName, runProcessSpec)
import Sol.Cache (cachedModule)
import Numeric (showHex)
import System.Directory (canonicalizePath, doesFileExist)
import System.Environment (getExecutablePath)
import System.FilePath (takeFileName, (</>))
import Text.Megaparsec (parse)
import Frontend.Diagnostics (renderParseFailure)

-- BLAKE3 over the printed AST, its first 128 bits as 32 hex digits
-- (Blake3.moduleHashHex; a pin writes it `#b3:` and the digits). Source
-- positions (marks, and names the parser makes from an offset) are removed
-- first: where code sits in the file is layout, not identity — same rule as
-- whitespace and comments.
hashAST :: [STop] -> String
hashAST tops = moduleHashHex (show (identityTops tops))

parseModuleFile :: FilePath -> IO (Either String (FilePath, String))
parseModuleFile path = fmap (fmap (\(p, h, _) -> (p, h))) (parseModuleSource path)

parseModuleSource :: FilePath -> IO (Either String (FilePath, String, [STop]))
parseModuleSource = parseModuleSourceWith (\_ _ -> pure ())

parseModuleSourceWith :: (FilePath -> String -> IO ()) -> FilePath -> IO (Either String (FilePath, String, [STop]))
parseModuleSourceWith record path = do
  ok <- doesFileExist path
  if not ok
    then pure (Left ("use: no such module file: " ++ path))
    else do
      src <- readFile path
      record path src
      result <- parseCachedSource path src
      pure $ case result of
        Left err -> Left ("use: module " ++ path ++ " does not parse:\n" ++ err)
        Right (h, tops) -> Right (path, h, tops)

-- Roots and imported files share the same parse artifact and AST pin hash.
parseCachedSource :: FilePath -> String -> IO (Either String (String, [STop]))
parseCachedSource path src = do
  features <- projectFeatures path
  cachedModule path (src ++ featuresTag features) $ pure $ case parse (programWith features) path src of
    Left e -> Left (renderParseFailure path src e)
    Right tops -> Right (hashAST tops, tops)

-- Modules of the toolchain that a program Sol runs gets another version of:
-- the native one is made of actors over sockets, and the VM's is a library on
-- its own server. The two have the same names and the same meaning, so an app
-- runs in Sol while it is written and compiles from the same source. This is a
-- list, not a rule about folders: sol/lib/http.sol, say, is another library
-- than std/http.fpr, not another version of it.
standIns :: [(FilePath, FilePath)]
standIns = [("std/live.fpr", "sol/lib/live.sol"), ("std/apihttp.fpr", "sol/lib/apihttp.sol")]

-- what a program gets for the file its `use` found: the file, unless it is the
-- toolchain's own and has a stand-in
standIn :: FilePath -> IO FilePath
standIn path = case [(own, sol) | (own, sol) <- standIns, takeFileName own == takeFileName path] of
  [] -> pure path
  (own, sol) : _ -> do
    home <- fprHome
    same <- (==) <$> canonicalizePath path <*> canonicalizePath (home </> own)
    there <- doesFileExist (home </> sol)
    pure (if same && there then home </> sol else path)

-- "name", "name#hash", "dir/name#hash", "name.sol#hash" — resolved
-- relative to the importing script's directory.  An extensionless spec
-- is LANGUAGE-MATCHED: the importer's own extension is tried first,
-- the sibling second (an .fpr program's `use "../std/std"` finds
-- std.fpr even though a std.sol sits beside it, and a .sol script's
-- finds std.sol) -- one grammar, two file suffixes, no shadowing.
--
-- The answer: the file, its hash, (whether the spec was pinned, the hash a pin
-- of it holds), and, parsed, its definitions. The two hashes differ for a
-- stand-in only: a pin names the module the program asked for.
resolveModule :: String -> FilePath -> String -> IO (Either String (FilePath, String, (Bool, String)))
resolveModule prefExt baseDir spec =
  fmap (fmap (\(p, h, pin, _) -> (p, h, pin))) (resolveModuleParsed prefExt baseDir spec)

resolveModuleParsed :: String -> FilePath -> String -> IO (Either String (FilePath, String, (Bool, String), [STop]))
resolveModuleParsed = resolveModuleParsedWith (\_ _ -> pure ())

resolveModuleParsedWith :: (FilePath -> String -> IO ()) -> String -> FilePath -> String -> IO (Either String (FilePath, String, (Bool, String), [STop]))
resolveModuleParsedWith record prefExt baseDir spec = do
  let (name, hashPart) = break (== '#') spec
      wantRaw = drop 1 hashPart
      wantHash = case pinForm wantRaw of PinB3 x -> x; _ -> wantRaw
      pinned = not (null wantHash)
      exts = if prefExt == ".fpr" then [".fpr", ".sol"] else [".sol", ".fpr"]
      explicit = any (`isSuffixOf` name) [".sol", ".fpr"]
      cands = if explicit then [name] else [name ++ e | e <- exts]
      mkPath f = if take 1 f == "/" then f else baseDir </> f
  hits <- filterM (doesFileExist . mkPath) cands
  -- importer-relative first; then the toolchain home (Home.hs), so a
  -- script anywhere can `use "sol/lib/base"` against the installed lib,
  -- and bare names like `use "proc"` fall back to `sol/lib/proc.sol`
  -- Installed packages (`fpr pkg`) come after the toolchain's files and before
  -- FPR_PATH, as they do for the compiler (Home.beyondImporter).
  let away = null hits && take 1 name /= "/"
      bare = not ('/' `elem` name)
      libCands = if bare then map ("sol/lib" </>) cands else []
  ownHits <- if away then mapM inHome (cands ++ libCands) else pure []
  -- the project's module aliases (fpr.toml [aliases]) come before its packages
  aliasHit <- if away && null [h | Just h <- ownHits] then inAliases exts baseDir name else pure Nothing
  pkgHit <- if away && null [h | Just h <- ownHits] && aliasHit == Nothing then inPackages exts baseDir name else pure Nothing
  homeHits <- if away && pkgHit == Nothing && aliasHit == Nothing then mapM underHome cands else pure []
  let homeFound = [h | Just h <- aliasHit : pkgHit : homeHits]
  libHits <- if away && null homeFound then mapM underHome libCands else pure []
  let path = case (hits, homeFound, [h | Just h <- libHits]) of
        (f : _, _, _) -> mkPath f
        ([], h : _, _) -> h
        ([], [], l : _) -> l
        _ -> case cands of (c : _) -> mkPath c; [] -> mkPath ""
  r <- case pinForm wantRaw of
    PinLegacy old | pinned -> pure (Left ("use: \"" ++ spec ++ "\" pins #" ++ old ++ ", a pre-1.0 module hash: " ++ legacyPinMessage))
    PinBad bad | pinned -> pure (Left ("use: \"" ++ spec ++ "\": #" ++ bad ++ " is not a module hash (a pin is `#b3:` and 32 hex digits)"))
    _ -> parseModuleSourceWith record path
  -- A module in none of those places may be a misspelt one: the one file
  -- with a near name in the same folder of a place searched is offered (the
  -- compiler's resolver does the same, Modules.hs). The message then names
  -- the other places first, in the compiler's words, so the path still ends
  -- where the editor expects it to (lsp/server/compiler-check.js).
  missing <- not <$> doesFileExist path
  guess <- if missing && away && not explicit
    then do
      home <- fprHome
      closestModule ([baseDir, home] ++ [home </> "sol/lib" | bare]) exts name
    else pure Nothing
  let offer e = case guess of
        Just x | "use: no such module file: " `isPrefixOf` e -> e ++ "  (nor in .fpr/deps, nor under $FPR_HOME). Did you mean \"" ++ x ++ "\"?"
        _ -> e
  case r of
    Left e -> pure (Left (offer e))
    Right (p, h, tops)
      | pinned && h /= wantHash ->
          pure $ Left
            ( "use: hash mismatch for " ++ name
                ++ ":\n  pinned  #" ++ showModuleHash wantHash
                ++ "\n  on disk #" ++ showModuleHash h
                ++ "\n(the module's AST changed since it was pinned)"
            )
      | otherwise -> do
          -- a pin names the module as it is compiled, so it was checked
          -- against that one; the stand-in comes with the toolchain
          stood <- standIn p
          if stood == p
            then pure (Right (p, h, (pinned, h), tops))
            else fmap (\(q, g, ts) -> (q, g, (pinned, h), ts)) <$> parseModuleSourceWith record stood

-- spawn `sol <path>` with `str x` on stdin; capture stdout. Hash
-- re-verified so a pinned module can never run drifted code.
--
-- The child runs under SOL_REPORT_COMMIT=1 so its commit names the
-- paths it wrote on stderr (Txn.childCommitMarker); they come back to
-- the caller, which refuses when they overlap this transaction's own
-- read/write sets — the read-before-run shape can never validate and
-- would re-run the child once per retry (see Txn.txChildOverlap).
runModule :: RetryPolicy -> FilePath -> String -> String -> IO (Either String (String, [FilePath]))
runModule policy path wantHash stdinStr = do
  r <- parseModuleFile path
  case r of
    Left e -> pure (Left e)
    Right (_, h)
      | h /= wantHash ->
          pure (Left ("run: module " ++ path ++ " changed since `use` (was #b3:" ++ wantHash ++ ", now #b3:" ++ h ++ ")"))
      | otherwise -> do
          self <- getExecutablePath
          result <- runProcessSpec (ProcessSpec [self,"sol","--retry-policy=" ++ retryPolicyName policy,path]
                     Nothing [("SOL_REPORT_COMMIT","1")] stdinStr Nothing)
          pure $ case result of
            Left why -> Left ("run: module " ++ path ++ ": " ++ why)
            Right (code,out,err) ->
              let (markers, errRest) = partition (childCommitMarker `isPrefixOf`) (lines err)
                  cpaths = concat [ps | m <- markers, (ps, _) <- reads (drop (length childCommitMarker) m)]
                  err' = unlines errRest
              in if code == 0 then Right (out,cpaths) else
                Left ("run: module " ++ path ++ " exited with code " ++ show code ++ (if null errRest then "" else ":\n" ++ err') ++ (if null out then "" else "\npartial stdout:\n" ++ out))
