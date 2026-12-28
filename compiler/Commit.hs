{-# LANGUAGE LambdaCase #-}

-- Commit.hs — `fpr commit`: module versioning into the local .fpr store.
--
-- The model (the fpr-commit design): <name>.fpr is a mutable SCRATCH
-- AREA for the id <name> — not the identity-bearing artifact.  `fpr
-- commit file.fpr` mints an immutable, hash-addressed version:
--
--     .fpr/store/b3-<hash>.fpr   the exact source bytes (content blob)
--     .fpr/versions.db           append-only "name version b3:hash"
--     .fpr/attested.db           append-only "b3:hash cost-model N": which
--                                cost model proved that version's bounds
--
-- The hash is the frontend's OWN pin hash (Modules.hashAST over the
-- pin-normalized tree — a Merkle root over the dependency tree), so a
-- committed version is addressable by the SAME `use "name#<hash>"`
-- syntax the compiler already prints on every unpinned use.  Module
-- resolution falls back to .fpr/store when the scratch file is gone or
-- has drifted from the pinned hash (Modules.loadModule).
--
-- Version classification is a SIGNATURE DIFF against the prior
-- version, per the design:
--   identical hash          -> no-op (nothing changed)
--   old signature <= new    -> PATCH bump  (compatible subset: every
--                              exported name keeps arity + declared
--                              sig and inferred type; additions are fine)
--   otherwise               -> MAJOR, refused without --major
-- The subset check is the commit-time face of the row-compatibility
-- question: a patch retains the checked inferred types and written contracts.
-- Equality is conservative; this is not semantic subsumption or an image certificate.
--
-- .fpr/versions.db is structurally pkgstore's model (content blobs +
-- append-only name/version->hash bindings): `fpr push` to a pkgstore
-- is blob upload + binding registration, nothing more.
--
-- ONE TEXT PER COMMIT.  The scratch file can be saved again at any moment
-- (`fpr watch` commits on every save), so a commit never goes back to the
-- disk for what it files.  The loader's read gives the hash and the text;
-- that text is what the store receives, for the module and for every
-- dependency.  The checker reads the file itself and says which hash it
-- judged: a different one means a save came in between, and the commit ends
-- with `SourceMoved` and nothing written.  Copying the file at the end
-- instead filed the later save's text under the earlier save's hash, a blob
-- no loader accepts and a version no later commit can follow.
module Commit (commitMain, commitWith, commitAt, CommitPoint (..), SourceMoved (..), pinMain, versionsMain, pushMain, pullMain) where

import Control.Exception (Exception, catch, onException, throwIO, try)
import Control.Monad (foldM, forM, forM_, unless, when)
import qualified Compile
import Cost (costModel)
import Data.Char (isDigit)
import qualified Data.IORef
import Data.IORef (newIORef, readIORef)
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, nub, sort)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Maybe (fromMaybe)
import Frontend.Syntax
import Frontend.Traverse (identityTops, patVars, sFree)
import Home (underHome)
import Blake3 (PinForm (..), pinForm, showModuleHash, storeBlobName)
import Modules (ModUnit (..), legacyPinMessage, loadModule)
import System.Directory (canonicalizePath, copyFile, createDirectoryIfMissing, doesFileExist, getCurrentDirectory, makeRelativeToCurrentDirectory, removeFile, renameFile)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath (makeRelative, splitDirectories, takeBaseName, takeDirectory, (</>))
import System.Posix.Process (getProcessID)
import System.Process (readProcess)
import System.Environment (lookupEnv)
import System.IO (hPutStrLn, stderr)

-- | How `commitAt` ends when the scratch file was saved again while it ran:
-- the file, the hash that was taken and the hash that was checked.  Nothing
-- was written, and the same commit, run again, takes what the file holds now.
-- It is raised and not exited with, because who runs it again differs: the
-- person, for `fpr commit` (commitWith refuses, with exit 1 as every refusal),
-- and the publisher itself, in its own process (Publish.settledCommit).
data SourceMoved = SourceMoved FilePath String String

instance Show SourceMoved where
  show (SourceMoved file hashed checked) =
    file ++ " changed while it was being committed (hashed as #" ++ showModuleHash hashed ++ ", checked as #" ++ showModuleHash checked ++ ")"

instance Exception SourceMoved

-- | Where a commit stands: `Hashed` once the loader has read the file and its
-- hash is known, `Checked` once every refusal is behind it and the store is
-- about to be written.
data CommitPoint = Hashed | Checked deriving (Eq, Show)

commitMain :: [String] -> IO ()
commitMain = commitWith (const (pure ()))

-- | `fpr commit` as the command: `commitAt`, with a save during the commit as
-- one more refusal.
commitWith :: (CommitPoint -> IO ()) -> [String] -> IO ()
commitWith at args = commitAt at args `catch` \moved@(SourceMoved file _ _) -> do
  hPutStrLn stderr ("commit refused: " ++ show moved ++ "; nothing was written")
  hPutStrLn stderr ("  fix: run it again: fpr commit " ++ file)
  exitFailure

-- | One commit, running `at` at each `CommitPoint`.  The command passes an
-- action that does nothing.  tests/SaveDuringPublish.hs saves the scratch file
-- again there, which is the race with an editor without any timing in it.
-- Every refusal is an exit, as it was, except `SourceMoved`.
commitAt :: (CommitPoint -> IO ()) -> [String] -> IO ()
commitAt at args = do
  let major = "--major" `elem` args
      files = [a | a <- args, not ("--" `isPrefixOf` a)]
  file <- case files of
    [f] -> pure f
    _ -> hPutStrLn stderr "usage: fpr commit <module.fpr> [--major]   (pin its uses first: fpr pin <module.fpr> [--deps] [--update[=spec,...]])" >> exitFailure >> pure ""
  cache <- newIORef M.empty
  r <- loadModule cache [] file
  mu <- case r of
    Left e -> hPutStrLn stderr e >> exitFailure >> undefined
    Right mu -> pure mu
  at Hashed
  -- THE CLOSURE RULE: a committed module must be closed under its pin
  -- hash.  (1) Every `use` in the transitive closure must be PINNED —
  -- an unpinned spec would resolve relative to wherever the blob sits,
  -- which for a store-resolved copy is the store directory: refuse,
  -- printing the exact pinned line to paste (the hashes are already
  -- computed).  (2) Every dependency source in the closure is copied
  -- into .fpr/store under its own hash, so store-fallback resolution
  -- works for the whole tree, not just the root.
  -- (3) A file outside this project (the toolchain's std, which nobody may
  -- edit to pin it) needs no refusal: its module hash already covers the
  -- hashes its uses resolved to, so the stored copy is written with those
  -- pins (storedCopy below) and keeps its identity.
  closure <- readIORefMap cache
  cwd <- getCurrentDirectory >>= canonicalizePath
  let outside p = let r = makeRelative cwd p in r == p || ".." `isPrefixOf` r
      unpinned =
        [ (p, a, spec, h)
          | (p, m) <- closure,
            not (outside p),
            TUse a spec <- muTops m,
            '#' `notElem` spec,
            let h = fromMaybe "?" (lookup a (muAliases m))
        ]
  unless (null unpinned) $ do
    mapM_
      (\(p, a, spec, h) ->
         hPutStrLn stderr ("  unpinned use in " ++ p ++ ":  " ++ a ++ " = use \"" ++ spec ++ "\".   -> pin it:  " ++ a ++ " = use \"" ++ spec ++ "#" ++ showModuleHash h ++ "\"."))
      unpinned
    hPutStrLn stderr "commit refused: committed modules must be closed under their pin hash (all uses pinned)"
    hPutStrLn stderr ("  fix: fpr pin " ++ file ++ " --deps   (pins every unpinned use above, dependencies first, in files under this directory)")
    exitFailure
  -- Check before any store/database mutation, including no-op commits.
  -- A committed blob is read from the store, outside any project: it cannot
  -- lean on this project's `profile` default
  -- (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md §1).
  unless (null [() | TSig "$profile" (_, TCon "$default" _) _ <- muTops mu]) $ do
    hPutStrLn stderr ("commit refused: " ++ file ++ " uses effect syntax under the project's default profile (fpr.toml); a committed module states its own")
    hPutStrLn stderr "  fix: start the file with `profile base, effects.`"
    exitFailure
  let debugOnly = freeBuiltinUses debugOnlyBuiltins (muTops mu)
  unless (null debugOnly) $ do
    hPutStrLn stderr ("commit refused: debug-only builtins " ++ intercalate ", " debugOnly ++ " report runtime internals no committed module may depend on (ARC amendment A4); keep them in tests")
    exitFailure
  (checked, inferred) <- checkedOrRefuse ("commit refused: " ++ file ++ " does not pass the checker (diagnostics above); nothing was written") (Compile.checkedInterface file)
  let name = takeBaseName file
      h = muHash mu
      newSig = sigOf (muTops mu) ++ inferredSig inferred
  -- The checker read the file for itself.  Its verdict and its interface are
  -- this version's only if it read what was hashed above.
  when (checked /= h) $ throwIO (SourceMoved file h checked)
  db <- readDb
  let mine = [(v, hh) | (n, v, hh) <- db, n == name]
  -- A bound is proved against a cost model.  This file's bounds may compose on
  -- those of versions an older model proved, so each of those is checked again
  -- before anything is written (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, D7).
  attested <- readAttested
  when (declaresBounds mu) $
    -- (by hash: the closure holds this file too, under its full path)
    forM_ [(p, m, d ++ "." ++ v) | (p, m) <- closure, muHash m /= h, declaresBounds m, (d, v) <- take 1 [(n, v) | (n, v, hh) <- reverse db, hh == muHash m]] $ \(p, m, version) -> do
      let before = attestedUnder attested (muHash m)
      when (before < Just costModel) $ do
        checkedOrRefuse ("commit refused: " ++ version ++ " was committed " ++ modelName before ++ ", and its bounds do not hold under cost model " ++ show costModel ++ " (above); nothing was written\n  fix: commit a version of " ++ takeWhile (/= '.') version ++ " whose bounds hold, then: fpr pin " ++ file ++ " --update=" ++ takeWhile (/= '.') version)
          (Compile.boundsHold p)
        attest (muHash m)
        putStrLn ("  " ++ version ++ " was committed " ++ modelName before ++ "; its bounds hold under cost model " ++ show costModel ++ " too")
  case reverse mine of
    [] -> do
      -- versions `fpr repin` retired (pre-1.0 blobs that no longer load)
      -- keep their numbers: the next one is a major version past them
      retiredOk <- doesFileExist retiredPath
      retired <- if retiredOk then readFile retiredPath else pure ""
      case reverse [v | l <- lines retired, (n : v : _) <- [words l], n == name] of
        (rv : _) -> do
          let v = bump True rv
          writeVersion (declaresBounds mu) outside closure name v mu
          putStrLn ("committed " ++ name ++ "." ++ v ++ "#" ++ showModuleHash h ++ "  (first version since " ++ rv ++ " was retired by `fpr repin`)")
        [] -> do
          writeVersion (declaresBounds mu) outside closure name "v1.0" mu
          putStrLn ("committed " ++ name ++ ".v1.0#" ++ showModuleHash h ++ "  (first version)")
    ((pv, ph) : _)
      | ph == h -> do
          _ <- storeUnit ph
          let before = attestedUnder attested h
              again = declaresBounds mu && before < Just costModel
          when again $ attest h
          putStrLn (name ++ "." ++ pv ++ "#" ++ showModuleHash h ++ " is already this exact content — no-op"
            ++ (if again then "; it was committed " ++ modelName before ++ ", and its bounds hold under cost model " ++ show costModel ++ " too" else ""))
      | otherwise -> do
          prior <- storeInterface ph
          (oldTops, oldInferred) <- case prior of
            Just x -> pure x
            Nothing
              | major -> do
                  hPutStrLn stderr ("  note: the prior version " ++ name ++ "." ++ pv ++ " cannot be re-checked by this compiler (above); nothing to compare, minting a major version")
                  pure ([], [("(prior " ++ pv ++ " cannot be re-checked)", "")])
              | otherwise -> do
                  hPutStrLn stderr ("commit refused: the prior version " ++ name ++ "." ++ pv ++ " (.fpr/store/" ++ storeBlobName ph ++ ") cannot be re-checked by this compiler (above),")
                  hPutStrLn stderr ("  so this version cannot be shown signature-compatible with it; re-run with --major to mint " ++ bump True pv)
                  exitFailure
                  pure ([], [])
          let oldSig = sigOf oldTops ++ inferredSig oldInferred
              compatible = oldSig `subsetOf` newSig
          if compatible
            then do
              let v = bump False pv
              writeVersion (declaresBounds mu) outside closure name v mu
              putStrLn ("committed " ++ name ++ "." ++ v ++ "#" ++ showModuleHash h ++ "  (patch: signature-compatible with " ++ pv ++ ")")
            else do
              let missing = nub [s | s <- oldSig, s `notElem` newSig]
                  -- a root-declared nominal type's identity is Type@<version
                  -- hash> (its runtime tid follows the unit hash), so an
                  -- export that mentions one differs in EVERY new version
                  renamed = [s | s <- missing, ('@' : ph) `isInfixOf` s, replaceAll ('@' : ph) ('@' : h) s `elem` newSig]
                  real = [s | s <- missing, s `notElem` renamed]
              mapM_ (\s -> hPutStrLn stderr ("  incompatible: " ++ pv ++ " exported `" ++ s ++ "`, this version does not")) real
              unless (null renamed) $
                hPutStrLn stderr ("  incompatible: " ++ show (length renamed) ++ " export(s) differ only because they mention this module's own nominal types, whose identity is Type@<version hash> (" ++ "@" ++ ph ++ " -> @" ++ h ++ "): a value of the old type is not a value of the new one")
              unless major $ do
                hPutStrLn stderr ("commit refused: not a compatible subset of " ++ pv ++ " — re-run with --major to mint " ++ bump True pv
                  ++ (if null real && not (null renamed) then " (only nominal type identities changed; pinned users keep " ++ pv ++ " from the store until re-pinned with `fpr pin --update`)" else ""))
                exitFailure
              let v = bump True pv
              writeVersion (declaresBounds mu) outside closure name v mu
              putStrLn ("committed " ++ name ++ "." ++ v ++ "#" ++ showModuleHash h ++ "  (MAJOR: breaks " ++ pv ++ "'s signature)")
  where
    inferredSig = map (\(n, t) -> "inferred " ++ n ++ " : " ++ t)
    declaresBounds m = not (null [() | TSig _ _ pres <- muTops m, Just (k, _) <- pres, k `elem` ["$work", "$alloc", "$live"]])
    attest h = appendFile' attestedPath (showModuleHash h ++ " cost-model " ++ show costModel ++ "\n")
    modelName = maybe "before cost models were recorded" (\n -> "under cost model " ++ show n)
    -- Every blob is the text its hash was taken from (muSrc), never a second
    -- read of the file it came from: see ONE TEXT PER COMMIT above.
    writeVersion bounded outside closure name v root = do
      at Checked
      let h = muHash root
      createDirectoryIfMissing True storeDir
      mapM_ (\(p, m) -> when (muHash m /= h) $ do
        let dest = storeDir ++ "/" ++ storeBlobName (muHash m)
        present <- doesFileExist dest
        unless present (writeBlob dest (if outside p then pinnedText m else snd (muSrc m)))) closure
      writeBlob (storeDir ++ "/" ++ storeBlobName h) (snd (muSrc root))
      appendFile' dbPath (name ++ " " ++ v ++ " " ++ showModuleHash h ++ "\n")
      when bounded $ attest h
    -- a toolchain module, with every unpinned use pinned to what it resolved to
    pinnedText m = foldl (\t (old, new) -> rewriteUse old new t) (snd (muSrc m))
      [ (spec, spec ++ "#" ++ showModuleHash dh)
        | TUse a spec <- muTops m, '#' `notElem` spec, Just dh <- [lookup a (muAliases m)] ]
    -- A blob appears whole or not at all.  A commit can be stopped part-way
    -- (`fpr watch` ends its publisher with SIGTERM), and half a file under a
    -- hash would stay: the `present` test above never writes that name again.
    writeBlob dest text = do
      pid <- getProcessID
      let tmp = dest ++ ".tmp-" ++ show pid
      (writeFile tmp text >> renameFile tmp dest) `onException` (doesFileExist tmp >>= \left -> when left (removeFile tmp))
    appendFile' p s = do
      createDirectoryIfMissing True ".fpr"
      appendFile p s
    -- The prior version is an immutable blob that the checker of its day
    -- admitted.  Its interface comes from the normal checker minus the
    -- safe/unsafe lint (Compile.recordedInterface): that lint tightens
    -- between releases and no edit can update a committed blob.  A prior
    -- version that no longer loads, reproduces its own hash, or TYPE-checks
    -- yields Nothing (refused, or a major version under --major).
    storeInterface h = do
      let p = storeDir ++ "/" ++ storeBlobName h
      ok <- doesFileExist p
      unless ok $ hPutStrLn stderr ("commit refused: prior version blob missing: " ++ p) >> exitFailure
      cache <- newIORef M.empty
      loaded <- loadModule cache [] p
      case loaded of
        Left e -> hPutStrLn stderr ("  prior version " ++ p ++ " cannot load: " ++ e) >> pure Nothing
        Right mu
          | muHash mu /= h -> do
              -- only possible for a blob committed before the closure rule:
              -- an unpinned use resolves to TODAY's file, so the blob no
              -- longer hashes to its own name
              let loose = [a ++ " = use \"" ++ spec ++ "\"" | TUse a spec <- muTops mu, '#' `notElem` spec]
              hPutStrLn stderr ("  prior version " ++ p ++ " no longer reproduces its hash (now #" ++ showModuleHash (muHash mu) ++ ")"
                ++ (if null loose then "" else ": it predates the closure rule and has unpinned use(s) " ++ intercalate ", " loose ++ ", which resolve to today's files")
                ++ "; if fpr 0.23 or earlier committed it, `fpr repin` gives it its present hash")
              pure Nothing
          | otherwise -> do
              r <- try (Compile.recordedInterface p)
              case r of
                Left (ExitFailure _) -> pure Nothing
                Left ExitSuccess -> pure Nothing
                Right interface -> pure (Just (muTops mu, interface))
    storeUnit h = do
      let p = storeDir ++ "/" ++ storeBlobName h
      ok <- doesFileExist p
      unless ok $ hPutStrLn stderr ("commit refused: prior version blob missing: " ++ p) >> exitFailure
      cache <- newIORef M.empty
      r <- loadModule cache [] p
      case r of
        Left e -> hPutStrLn stderr ("commit refused: prior version cannot load: " ++ e) >> exitFailure >> undefined
        Right mu -> do
          unless (muHash mu == h) $ hPutStrLn stderr "commit refused: prior version blob hash mismatch" >> exitFailure
          pure mu

-- ---- fpr pin: write the pins `fpr commit` asks for --------------------------
--
--   fpr pin <module.fpr>             pin every unpinned `use "spec"` in the file
--                                    to the hash it resolves to now
--   fpr pin <module.fpr> --deps      first do the same, recursively and
--                                    dependencies first, for every scratch module
--                                    of the closure under the current directory
--                                    (never the toolchain's files, never
--                                    .fpr/store)
--   fpr pin <module.fpr> --update    also RE-pin pinned uses whose scratch source
--                                    has moved on: the supported migration (the
--                                    old pin keeps resolving from the store until
--                                    you run this)
--   fpr pin <module.fpr> --update=std/actor,ep
--                                    re-pin only those specs, plus any pin whose
--                                    module this run rewrote (the cascade)
--   --dry-run                        print the edits, write nothing
--
-- Edits are textual and exact: only the string literal after `use` changes,
-- so comments and layout survive.  A file whose re-pinned form no longer
-- loads is restored and reported.  Nothing is committed: run `fpr commit`
-- afterwards, dependencies first (the order this command printed).
pinMain :: [String] -> IO ()
pinMain args = do
  let flags = [a | a <- args, "--" `isPrefixOf` a]
      files = [a | a <- args, not ("--" `isPrefixOf` a)]
      updateOnly = concat [splitComma (drop (length "--update=") f) | f <- flags, "--update=" `isPrefixOf` f]
      unknown = [f | f <- flags, f `notElem` ["--deps", "--dry-run", "--update"], not ("--update=" `isPrefixOf` f)]
      mode = PinMode ("--deps" `elem` flags) ("--dry-run" `elem` flags) ("--update" `elem` flags) updateOnly
  unless (null unknown) $ hPutStrLn stderr ("pin: unknown flag(s): " ++ unwords unknown) >> exitFailure
  file <- case files of
    [f] -> pure f
    _ -> hPutStrLn stderr "usage: fpr pin <module.fpr> [--deps] [--update | --update=spec,...] [--dry-run]" >> exitFailure >> pure ""
  ok <- doesFileExist file
  unless ok $ hPutStrLn stderr ("pin: no such file: " ++ file) >> exitFailure
  cwd <- getCurrentDirectory >>= canonicalizePath
  root <- canonicalizePath file
  (_, order) <- pinFile mode cwd ([], []) root
  rel <- mapM makeRelativeToCurrentDirectory (reverse order)
  putStrLn
    ( if null rel
        then "pin: nothing to change"
        else (if pmDry mode then "pin: would rewrite " else "pin: rewrote ") ++ show (length rel) ++ " file(s), commit them in this order: " ++ unwords rel
    )
  where
    splitComma t = case break (== ',') t of
      (a, ',' : b) -> filter (not . null) [a] ++ splitComma b
      (a, _) -> filter (not . null) [a]

versionsMain :: [String] -> IO ()
versionsMain args = do
  db <- readDb
  let sel = case args of [n] -> [e | e@(n', _, _) <- db, n' == n]; _ -> db
  case sel of
    [] -> putStrLn "(no committed versions)"
    es -> mapM_ (\(n, v, h) -> putStrLn (n ++ "." ++ v ++ "  use \"" ++ n ++ "#" ++ showModuleHash h ++ "\"")) es

pushMain :: [String] -> IO ()
pushMain args = do
  name <- case args of
    [n] -> pure n
    _ -> hPutStrLn stderr "usage: fpr push <name>   (pushes every committed version)" >> exitFailure >> pure ""
  srv <- serverUrl
  db <- readDb
  let mine = [(v, h) | (n, v, h) <- db, n == name]
  when (null mine) $ hPutStrLn stderr ("push: no committed versions of " ++ name) >> exitFailure
  mapM_
    ( \(v, h) -> do
        let blob = storeDir ++ "/" ++ storeBlobName h
        up <- curl ["-X", "POST", "--data-binary", "@" ++ blob, srv ++ "/upload"]
        case jstr "hash" up of
          Nothing -> hPutStrLn stderr ("push: upload failed: " ++ up) >> exitFailure
          Just sh -> do
            r <- curl ["-X", "POST", "-H", "Content-Type: application/json",
                       "-d", "{\"hash\":\"" ++ sh ++ "\"}",
                       srv ++ "/index/" ++ name ++ "/" ++ v]
            putStrLn ("pushed " ++ name ++ "." ++ v ++ "  pin #" ++ showModuleHash h ++ "  blob " ++ take 18 sh ++ "…  " ++ (if "already" `isInfixOf` r then "(already registered)" else "ok"))
    )
    mine

pullMain :: [String] -> IO ()
pullMain args = do
  spec <- case args of
    [n] -> pure n
    _ -> hPutStrLn stderr "usage: fpr pull <name>[.vX.Y]" >> exitFailure >> pure ""
  srv <- serverUrl
  let (name, wantV) = case break (== '.') spec of
        (n, "") -> (n, Nothing)
        (n, '.' : v) -> (n, Just v)
        (n, _) -> (n, Nothing)
  idx <- curl [srv ++ "/index/" ++ name]
  vs <- case versionsOf idx of
    [] -> hPutStrLn stderr ("pull: no such package: " ++ name ++ " (" ++ take 80 idx ++ ")") >> exitFailure >> pure []
    xs -> pure xs
  let pick = case wantV of
        Nothing -> [last vs]
        Just v -> [p | p@(v', _) <- vs, v' == v]
  case pick of
    [] -> hPutStrLn stderr ("pull: version not found; available: " ++ show (map fst vs)) >> exitFailure
    ((v, sh) : _) -> do
      blob <- curl [srv ++ "/blob/" ++ sh]
      let tmp = ".fpr/pull.tmp.fpr"
      createDirectoryIfMissing True storeDir
      writeFile tmp blob
      cache <- newIORef M.empty
      r <- loadModule cache [] tmp
      case r of
        Left e -> hPutStrLn stderr ("pull: fetched blob does not load: " ++ e) >> exitFailure
        Right mu -> do
          let ph = muHash mu
          copyFile tmp (storeDir ++ "/" ++ storeBlobName ph)
          db <- readDb
          unless (any (\(n', v', h') -> n' == name && v' == v && h' == ph) db) $
            appendFile dbPath (name ++ " " ++ v ++ " " ++ showModuleHash ph ++ "\n")
          putStrLn ("pulled " ++ name ++ "." ++ v ++ " -> .fpr/store, pin it:  use \"" ++ name ++ "#" ++ showModuleHash ph ++ "\"")
  where
    -- the /index/{name} JSON: versions:[{version,hash,...},...] in order
    versionsOf s = go s
      where
        go t = case jstr "version" t of
          Nothing -> []
          Just v ->
            let rest = drop 1 (snd (break (== '}') t))
             in case jstr "hash" t of
                  Just h -> (v, h) : go rest
                  Nothing -> go rest

-- Helpers

readIORefMap :: Data.IORef.IORef (M.Map FilePath ModUnit) -> IO [(FilePath, ModUnit)]
readIORefMap ref = M.toList <$> readIORef ref

dbPath, storeDir :: FilePath
dbPath = ".fpr/versions.db"
storeDir = ".fpr/store"

-- one line per binding, append-only: name<SP>version<SP>hash
retiredPath :: FilePath
retiredPath = ".fpr/versions.retired"

-- | The cost models versions were proved under, oldest record first.  A side
-- record and not part of the hash: a new model then moves no pin.
attestedPath :: FilePath
attestedPath = ".fpr/attested.db"

readAttested :: IO [(String, Int)]
readAttested = do
  ok <- doesFileExist attestedPath
  ls <- if ok then lines <$> readFile attestedPath else pure []
  -- read it all now: the same run appends to this file
  length ls `seq` pure [(h, read n) | l <- ls, [t, "cost-model", n] <- [words l], PinB3 h <- [pinForm t], not (null n), all isDigit n]

-- | The newest model that proved a version's bounds, if any was recorded.
attestedUnder :: [(String, Int)] -> String -> Maybe Int
attestedUnder records h = case [n | (h', n) <- records, h' == h] of
  [] -> Nothing
  ns -> Just (maximum ns)

readDb :: IO [(String, String, String)]
readDb = do
  ok <- doesFileExist dbPath
  if not ok
    then pure []
    else do
      ls <- lines <$> readFile dbPath
      let entries = [(n, v, pinForm h) | l <- ls, [n, v, h] <- [words l]]
          legacy = [n ++ " " ++ v ++ " " ++ h | (n, v, PinLegacy h) <- entries]
      case legacy of
       [] -> pure ()
       (l0 : _) -> do
        hPutStrLn stderr (dbPath ++ ": " ++ show (length legacy) ++ " version(s) recorded with a pre-1.0 module hash (FNV-1a-64), e.g. " ++ l0)
        hPutStrLn stderr ("  " ++ legacyPinMessage)
        exitFailure
      pure [(n, v, h) | (n, v, PinB3 h) <- entries]

-- ---- the exported signature of a module ---------------------------------
-- name + arity for every binding, full rendered sig for every TSig,
-- constructor shapes for every Type.  Sorted, so subset = compatibility.
sigOf :: [STop] -> [String]
sigOf source =
  let tops = identityTops source
   in sort $
    [ "fn " ++ n ++ "/" ++ show (length ps) | TBind n ps _ _ <- tops ]
      -- the resource bounds are part of the written interface: a changed
      -- bound (wider or tighter) is a different signature, hence a major
      -- version -- callers compose on the declared bound
      ++ [ "sig " ++ n ++ " : " ++ show (ps, r) ++ " | contracts " ++ show pres | TSig n (ps, r) pres <- tops ]
      ++ [ "type " ++ n ++ " " ++ show (lin, ps, cs) | TType n lin ps cs <- tops ]

subsetOf :: [String] -> [String] -> Bool
subsetOf old new = all (`elem` new) old

bump :: Bool -> String -> String
bump major v =
  let (mj, mn) = case break (== '.') (dropWhile (== 'v') v) of
        (a, '.' : b) -> (readI a, readI b)
        (a, _) -> (readI a, 0)
      readI s = fromMaybe 0 (readMaybe s)
      readMaybe s = case reads s of [(x, "")] -> Just x; _ -> Nothing :: Maybe Int
   in if major then "v" ++ show (mj + 1) ++ ".0" else "v" ++ show mj ++ "." ++ show (mn + 1)

replaceAll :: String -> String -> String -> String
replaceAll from to = go
  where
    go [] = []
    go t@(c : rest)
      | from `isPrefixOf` t = to ++ go (drop (length from) t)
      | otherwise = c : go rest

-- Run a checker step that reports through exitFailure; on failure name what
-- was refused (the checker's own diagnostics are already printed above).
checkedOrRefuse :: String -> IO a -> IO a
checkedOrRefuse why act = do
  r <- try act
  case r of
    Right x -> pure x
    Left (ExitFailure _) -> hPutStrLn stderr why >> exitFailure
    Left ExitSuccess -> throwIO ExitSuccess

data PinMode = PinMode {pmDeps :: Bool, pmDry :: Bool, pmUpdateAll :: Bool, pmUpdateOnly :: [String]}

-- (visited, rewritten newest-first) threaded through a post-order walk.
pinFile :: PinMode -> FilePath -> ([FilePath], [FilePath]) -> FilePath -> IO ([FilePath], [FilePath])
pinFile mode cwd (visited, changed) path
  | path `elem` visited = pure (visited, changed)
  | otherwise = do
      src <- readFile path
      length src `seq` pure ()
      loaded <- freshLoad path
      tops <- case loaded of
        Left e -> hPutStrLn stderr e >> exitFailure >> pure []
        Right mu -> pure (muTops mu)
      let dir = takeDirectory path
      targets <- forM [(a, spec) | TUse a spec <- tops] $ \(_, spec) -> do
        let (nm, h) = specPartsP spec
        p <- resolveScratch dir nm
        pure (spec, nm, h, p)
      -- dependencies first: a scratch dependency under this tree that this
      -- run may rewrite (unpinned, or pinned and selected for --update)
      let recurseInto (_, nm, h, p) = case p of
            Just q | pmDeps mode && local q && (null h || updating nm || pmUpdateAll mode || not (null (pmUpdateOnly mode))) -> Just q
            _ -> Nothing
      (visited', changed') <-
        foldM (\acc t -> maybe (pure acc) (pinFile mode cwd acc) (recurseInto t)) (path : visited, changed) targets
      -- then this file, from each dependency's CURRENT hash
      edits <- fmap concat $ forM targets $ \(spec, nm, h, p) -> case p of
        Nothing
          | null h -> hPutStrLn stderr ("pin: cannot resolve " ++ show spec ++ " from " ++ path) >> exitFailure >> pure []
          | otherwise -> pure []
        Just q -> do
          let cascaded = q `elem` changed'
          if not (null h) && not (updating nm || cascaded)
            then pure []
            else
              if pmDry mode && cascaded
                then pure [(spec, nm ++ "#<new hash>")]
                else do
                  r <- freshLoad q
                  case r of
                    Left e -> hPutStrLn stderr e >> exitFailure >> pure []
                    Right mu
                      | muHash mu == h -> pure []
                      | otherwise -> pure [(spec, nm ++ "#" ++ showModuleHash (muHash mu))]
      if null edits
        then pure (visited', changed')
        else do
          shown <- makeRelativeToCurrentDirectory path
          mapM_ (\(old, new) -> putStrLn ("  " ++ shown ++ ": use \"" ++ old ++ "\" -> use \"" ++ new ++ "\"")) edits
          if pmDry mode
            then pure (visited', path : changed')
            else do
              let src' = foldl (\t (old, new) -> rewriteUse old new t) src edits
              writeFile path src'
              check <- freshLoad path
              case check of
                Right _ -> pure (visited', path : changed')
                Left e -> do
                  writeFile path src
                  hPutStrLn stderr ("pin: " ++ shown ++ " does not load once re-pinned; restored it:\n" ++ e)
                  exitFailure
                  pure (visited', changed')
  where
    updating nm = pmUpdateAll mode || nm `elem` pmUpdateOnly mode
    local q =
      let r = makeRelative cwd q
       in r /= q && take 1 (splitDirectories r) /= [".fpr"] && not (".." `isPrefixOf` r)
    freshLoad q = do
      cache <- newIORef M.empty
      loadModule cache [] q

-- The same lookup `use` makes for the SCRATCH file of a spec (Modules.loadDeps):
-- importer-relative first, then the toolchain home / FPR_PATH roots.
resolveScratch :: FilePath -> String -> IO (Maybe FilePath)
resolveScratch dir nm = do
  let f = if ".fpr" `isSuffixOf` nm then nm else nm ++ ".fpr"
      p0 = if take 1 f == "/" then f else dir </> f
  here <- doesFileExist p0
  if here
    then Just <$> canonicalizePath p0
    else
      if take 1 nm == "/"
        then pure Nothing
        else underHome f >>= maybe (pure Nothing) (fmap Just . canonicalizePath)

specPartsP :: String -> (String, String)
specPartsP spec = let (n, h) = break (== '#') spec in (n, case pinForm (drop 1 h) of PinB3 x -> x; _ -> drop 1 h)

-- Replace the string literal of `use "old"` (any blanks after `use`) by
-- `use "new"`; every other byte is kept.
rewriteUse :: String -> String -> String -> String
rewriteUse old new = go
  where
    lit = "\"" ++ old ++ "\""
    go [] = []
    go t@(c : rest)
      | "use" `isPrefixOf` t,
        (ws, after) <- span (`elem` " \t") (drop 3 t),
        lit `isPrefixOf` after =
          "use" ++ ws ++ "\"" ++ new ++ "\"" ++ go (drop (length lit) after)
      | otherwise = c : go rest

-- Builtins for tests and debugging only (ARC amendment A4): they report
-- runtime internals the spec does not name, so no committed module uses them.
debugOnlyBuiltins :: [String]
debugOnlyBuiltins = ["Debug.arcLive"]

-- Which of these builtins a module uses.
freeBuiltinUses :: [String] -> [STop] -> [String]
freeBuiltinUses names tops = nub [v | v <- concatMap used tops, v `elem` names, v `notElem` defined]
  where
    defined = [n | TBind n _ _ _ <- tops]
    used = \case
      TBind _ ps gs body -> clause (concatMap patVars ps) gs body
      TStruct _ _ fs -> concatMap (sFree . snd) fs
      TEval e -> sFree e
      _ -> []
    clause bound gs body = case gs of
      [] -> free bound body
      GBool e : rest -> free bound e ++ clause bound rest body
      GPat p e : rest -> free bound e ++ clause (patVars p ++ bound) rest body
    free bound = filter (`notElem` bound) . sFree

-- ---- push / pull: the pkgstore seam, wired -----------------------------
-- .fpr IS pkgstore one level down (docs/VERSIONING.md), so push is two
-- HTTP calls and pull is three.  The server's hash is sha256 over the
-- blob bytes; OUR identity is the AST pin hash — so pull re-derives the
-- pin hash by parsing the fetched source, and the store entry lands
-- under the name `use "x#<pin>"` actually resolves.  curl does the
-- transport (PKGSTORE_URL, default http://127.0.0.1:8323).

serverUrl :: IO String
serverUrl = fromMaybe "http://127.0.0.1:8323" <$> lookupEnv "PKGSTORE_URL"

curl :: [String] -> IO String
curl as = readProcess "curl" ("-s" : as) ""

-- crude but sufficient: pull "key":"value" pairs out of flat JSON
jstr :: String -> String -> Maybe String
jstr key s = case breakOn ("\"" ++ key ++ "\":") s of
  Nothing -> Nothing
  Just rest ->
    let v = drop 1 (dropWhile (/= '"') (drop (length key + 3) rest))
     in Just (takeWhile (/= '"') v)
  where
    breakOn pat str = go str
      where
        go [] = Nothing
        go t@(_ : r) = if pat `isPrefixOf` t then Just t else go r

