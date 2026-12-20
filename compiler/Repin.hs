{-# LANGUAGE ScopedTypeVariables #-}
-- fpr repin: move a tree's module hashes to the one `fpr` computes now
-- (Modules.hashAST), from either hash before it:
--   * the positional hash, 0.19 to 0.23: BLAKE3, written `b3:` as today's, but
--     over a printout holding source offsets (Modules.positionalHashAST);
--   * the pre-1.0 hash before that: FNV-1a-64, 16 hex digits
--     (Modules.legacyHashAST).
--
-- Run from the directory that holds .fpr (or the tree's root).  It
--   * gives every committed blob in .fpr/store its present name
--     (b3-<32hex>.fpr), re-pinning the blob's own uses first;
--   * rewrites every `use "name#<old>"` in the .fpr, .sol and .in files under
--     the given paths (default: the current directory), and every
--     `"vX.Y#<old>"` in their fpr.toml files;
--   * rewrites .fpr/versions.db;
--   * removes the migrated blobs' old names from the local store.
--
-- An old pin is located as the store blob of that name in this tree, else
-- the scratch file the spec names when its old hash matches, else the blob
-- in the toolchain home's store.  The old hash of a file is recomputed exactly
-- as it was, over the pin-normalized AST, so a pin is only ever mapped to the
-- module it named.  The new hash is the one `fpr` computes when it loads the
-- re-pinned module.
--
-- The positional and the present hash are written alike.  A `b3:` pin whose
-- module already has that hash is left as it is, and so is one that names no
-- module here (it did not load before either); those are listed.
module Repin (repinMain) where

import Control.Exception (SomeException, evaluate, fromException, onException, throwIO, try)
import Control.Monad (forM, forM_, unless, when)

import Data.IORef
import Data.List (isPrefixOf, nub, sort, stripPrefix)
import qualified Data.Map.Strict as M
import System.Directory
import System.Exit (ExitCode, exitFailure)
import System.FilePath
import System.IO (hPutStrLn, stderr)
import Text.Megaparsec (parse)
import Frontend.Diagnostics (renderParseFailure)

import Blake3 (PinForm (..), pinForm, showModuleHash, storeBlobName)
import Frontend.ProjectProfile (programFor)
import Frontend.Syntax (STop (..))
import Home (beyondImporter, underHome)
import Modules (ModUnit (..), legacyHashAST, loadModule, positionalHashAST, specFile, specParts)

-- which of the two earlier hashes an old pin is
data Era = Fnv | Positional
  deriving (Eq, Ord, Enum, Bounded)

-- an old hash is its bare digits: 16 of FNV, 32 of BLAKE3
eraOf :: String -> Era
eraOf h = if length h == 16 then Fnv else Positional

data St = St
  { stMap :: IORef (M.Map String String),        -- old digits -> new (equal when a b3 pin is current)
    stLegacy :: IORef (M.Map (Era, FilePath) String), -- canonical path -> old hash
    stOldBlobs :: IORef [FilePath],              -- local blobs stored under a new name
    stRoots :: [FilePath]                        -- canonical roots being rewritten
  }

repinMain :: [String] -> IO ()
repinMain args
  | any (`elem` ["-h", "--help"]) args = putStrLn usage
  | any ("-" `isPrefixOf`) args = hPutStrLn stderr usage >> exitFailure
  | otherwise = do
      let roots0 = if null args then ["."] else args
      roots <- mapM canonicalizePath roots0
      st <- St <$> newIORef M.empty <*> newIORef M.empty <*> newIORef [] <*> pure roots
      r <- try (run st roots) :: IO (Either SomeException ())
      case r of
        Left e | Just (_ :: ExitCode) <- fromException e -> throwIO e
        Left e -> hPutStrLn stderr ("repin: " ++ show e) >> exitFailure
        Right () -> pure ()
  where
    usage = "usage: fpr repin [PATH ...]   re-pin a tree's module hashes from before 0.24 (#b3: hashes that held source offsets, and 16-hex FNV ones) (default PATH: .)"

run :: St -> [FilePath] -> IO ()
run st roots = do
  files <- concat <$> mapM walk roots
  -- every module's old hash is taken first, while every file still reads
  -- as before
  forM_ [f | f <- files, takeExtension f == ".fpr"] $ \f -> canonicalizePath f >>= \p -> forM_ [minBound ..] $ \era -> legacyHash st era p
  storeOk <- doesDirectoryExist storeDir
  blobs <- if storeOk then sort . concatMap blobHash <$> listDirectory storeDir else pure []
  changed <- newIORef ([] :: [FilePath])
  -- Passes until nothing moves: a blob from before the closure rule may
  -- `use` a working file unpinned, so it loads only once that file is
  -- re-pinned, and a working file's pin may need that blob.
  let pass = do
        before <- M.size <$> readIORef (stMap st)
        blobErrs <- fmap concat $ forM blobs $ \b -> map ((,) b) <$> attempt (migrate st b Nothing)
        fileErrs <- fmap concat $ forM files $ \f -> do
          src <- readFile f
          _ <- evaluate (length src)
          -- a dependency in fpr.toml names a version, not a file
          let manifest = takeFileName f == "fpr.toml"
              literal = if manifest then versionLiteral else useLiteral
              hint nm = if manifest then Nothing else Just (takeDirectory f, nm)
          es <- fmap concat $ forM (pinsIn literal src) $ \(nm, old) ->
            map (\e -> (old, f ++ ": " ++ nm ++ "#" ++ showOld old ++ ": " ++ e)) <$> attempt (migrate st old (hint nm))
          m <- readIORef (stMap st)
          let src' = rewritePins literal m src
          when (src' /= src) $ writeFile f src' >> modifyIORef' changed (f :)
          pure es
        after <- M.size <$> readIORef (stMap st)
        if after > before then pass else pure (blobErrs, nub fileErrs)
  (allBlobErrs, allErrs) <- pass
  -- a b3 pin or blob with no module behind it may be a present hash, so it
  -- is reported and left; a 16-hex one is certainly old
  let errs = [e | (h, e) <- allErrs, eraOf h == Fnv]
      blobErrs = [b | b@(h, _) <- allBlobErrs, eraOf h == Fnv]
      left = [e | (h, e) <- allErrs, eraOf h == Positional]
        ++ [storeDir </> blobFile h ++ ": " ++ firstLine e | (h, e) <- allBlobErrs, eraOf h == Positional]
  unless (null errs) $ do
    n <- length . nub <$> readIORef changed
    hPutStrLn stderr ("repin: " ++ show (length errs) ++ " pin(s) could not be re-pinned (" ++ show n ++ " file(s) were rewritten so far; the 16-hex store blobs and versions.db are kept):")
    mapM_ (hPutStrLn stderr . ("  " ++)) errs
    exitFailure
  -- A committed blob that no working file reaches and that does not load
  -- (e.g. it `use`s a file beside its old self unpinned, from before the
  -- closure rule) has no BLAKE3 hash: it is RETIRED -- its 16-hex blob
  -- stays in the store as a record, and its versions.db line moves to
  -- .fpr/versions.retired.
  let retired = M.fromList [(b, e) | (b, e) <- blobErrs]
  -- 3. versions.db
  dbOk <- doesFileExist versionsDb
  (dbLines, gone) <-
    if not dbOk
      then pure (0, [])
      else do
        db <- readFile versionsDb
        _ <- evaluate (length db)
        m <- readIORef (stMap st)
        out <- forM (lines db) $ \l -> case words l of
          [n, v, h] | PinLegacy old <- pinForm h -> case (M.lookup old m, M.lookup old retired) of
            (Just new, _) -> pure (Right (unwords [n, v, showModuleHash new]))
            (_, Just _) -> pure (Left l)
            -- no blob at all: nothing can load this version either
            _ -> pure (Left (l ++ "  # no blob"))
          [n, v, h] | PinB3 old <- pinForm h, Just new <- M.lookup old m -> pure (Right (unwords [n, v, showModuleHash new]))
          _ -> pure (Right l)
        writeFile versionsDb (unlines [l | Right l <- out])
        let gone = [l | Left l <- out]
        unless (null gone) $ do
          let rp = ".fpr" </> "versions.retired"
          had <- doesFileExist rp
          old <- if had then readFile rp else pure ""
          _ <- evaluate (length old)
          writeFile rp $
            old
              ++ (if had then "" else "# versions retired by `fpr repin` (1.0): their pre-1.0 blob does not load (or is missing),\n# so it has no BLAKE3 hash; a blob is kept as .fpr/store/<hash>.fpr.  name version fnv-hash\n")
              ++ unlines gone
        pure (length [() | Right _ <- out], gone)
  -- 4. the migrated blobs' old names go
  olds <- readIORef (stOldBlobs st)
  mapM_ removeFile (nub olds)
  m <- M.filterWithKey (/=) <$> readIORef (stMap st)
  n <- length . nub <$> readIORef changed
  putStrLn
    ( "repin: " ++ show (M.size m) ++ " module hash(es) re-pinned as #b3:, "
        ++ show n ++ " file(s) rewritten, "
        ++ show (length (nub olds)) ++ " store blob(s) renamed"
        ++ (if dbOk then ", " ++ versionsDb ++ " (" ++ show dbLines ++ " line(s))" else "")
    )
  forM_ (M.toList m) $ \(o, h) -> putStrLn ("  #" ++ showOld o ++ " -> #" ++ showModuleHash h)
  unless (null left) $ do
    putStrLn ("repin: " ++ show (length left) ++ " #b3: pin(s) or blob(s) left as they are (no module here has that hash, or it does not load):")
    mapM_ (putStrLn . ("  " ++)) left
  unless (M.null retired && null gone) $ do
    putStrLn ("repin: " ++ show (M.size retired) ++ " store blob(s) retired (they do not load; kept as 16-hex blobs; " ++ show (length gone) ++ " versions.db line(s) moved to .fpr/versions.retired):")
    forM_ (M.toList retired) $ \(b, e) -> putStrLn ("  #" ++ b ++ ": " ++ firstLine e)
  where
    attempt act = do
      r <- try act :: IO (Either SomeException String)
      pure (either (\e -> [show e]) (const []) r)

firstLine :: String -> String
firstLine e = case filter (not . null) (lines e) of
  (a : b : _) | "user error (the re-pinned" `isPrefixOf` a -> b
  (a : _) -> a
  [] -> e

storeDir, versionsDb :: FilePath
storeDir = ".fpr" </> "store"
versionsDb = ".fpr" </> "versions.db"

-- what follows `#` in a pin, as bare digits
pinDigits :: String -> Maybe String
pinDigits h = case pinForm h of
  PinLegacy x -> Just x
  PinB3 x -> Just x
  PinBad _ -> Nothing

showOld :: String -> String
showOld h = if eraOf h == Fnv then h else showModuleHash h

-- the store's file name for an old hash, and back
blobFile :: String -> FilePath
blobFile h = if eraOf h == Fnv then h ++ ".fpr" else storeBlobName h

blobHash :: FilePath -> [String]
blobHash f =
  [ h
    | takeExtension f == ".fpr",
      Just h <- [pinDigits (maybe base ("b3:" ++) (stripPrefix "b3-" base))]
  ]
  where
    base = dropExtension f

-- The new hash of the module an old pin names; the hint is the importer's
-- directory and the spec's name, for the scratch-file lookup.
migrate :: St -> String -> Maybe (FilePath, String) -> IO String
migrate st old hint = do
  m <- readIORef (stMap st)
  case M.lookup old m of
    Just new -> pure new
    Nothing -> do
      hinted <- case hint of
        Nothing -> pure Nothing
        Just (dir, nm) -> do
          let p0 = specFile dir nm
          here <- doesFileExist p0
          hit <- if here then Just <$> canonicalizePath p0 else beyondImporter dir nm >>= traverse canonicalizePath
          forM hit $ \p -> (,) p <$> legacyHash st era p
      let scratch = case hinted of
            Just (p, Right h) | h == old -> Just p
            _ -> Nothing
      let localBlob = storeDir </> blobFile old
      local <- doesFileExist localBlob >>= \there -> if there then blobIs localBlob else pure Nothing
      homeBlob <- if local /= Nothing then pure Nothing else underHome localBlob
      home <- maybe (pure Nothing) blobIs homeBlob
      -- this tree's blob first: it is the committed copy (the same tree
      -- as a matching scratch file), and it must move to its new name
      case (local, scratch, home) of
        (Just Old, _, _) -> fromBlob localBlob True
        (Just Current, _, _) -> record old
        (_, Just p, _) -> fromScratch p
        (_, _, Just Old) | Just hp <- homeBlob -> fromBlob hp False
        (_, _, Just Current) -> record old
        _ -> do
          -- a b3 pin of a working file may be its present hash
          current <- if era == Fnv then pure False else maybe (pure False) (isNow . fst) hinted
          if current
            then record old
            else
              fail
                ( "no module has the hash #" ++ showOld old
                    ++ maybe "" (\(d, nm) -> " (pinned as " ++ nm ++ " under " ++ d ++ ")") hint
                    ++ ": neither the scratch file nor " ++ localBlob
                )
  where
    era = eraOf old
    record new = modifyIORef' (stMap st) (M.insert old new) >> pure new
    isNow p = either (const False) (== old) <$> loadedHash p
    -- A 16-hex name is old. A b3 one is old when the blob's positional hash is
    -- its name, current when its present hash is, and otherwise not its module.
    blobIs path
      | era == Fnv = pure (Just Old)
      | otherwise = do
          lh <- legacyHash st era =<< canonicalizePath path
          if lh == Right old
            then pure (Just Old)
            else (\now -> if now then Just Current else Nothing) <$> isNow path
    -- a committed blob: re-pin its uses, load it under its new pins, store it
    -- as b3-<new>.fpr
    fromBlob path isLocal = do
      src <- readFile path
      _ <- evaluate (length src)
      _ <- legacyHash st era =<< canonicalizePath path
      src' <- repinText (takeDirectory path) src
      let tmp = storeDir </> ("repin-" ++ old ++ ".fpr")
      createDirectoryIfMissing True storeDir
      writeFile tmp src'
      new <- hashOf tmp `onException` removeFile tmp
      removeFile tmp
      -- an unchanged hash is an unchanged blob
      unless (new == old) $ do
        writeFile (storeDir </> storeBlobName new) src'
        when isLocal $ modifyIORef' (stOldBlobs st) (path :)
      record new
    -- a working file: re-pin it in place when it is under a root being
    -- rewritten; a file elsewhere must not need it
    fromScratch path = do
      src <- readFile path
      _ <- evaluate (length src)
      src' <- repinText (takeDirectory path) src
      when (src' /= src) $ do
        unless (any (\r -> r == path || addTrailingPathSeparator r `isPrefixOf` path) (stRoots st)) $
          fail (path ++ " (pinned as #" ++ old ++ ") has old pins of its own and is outside the paths being re-pinned: repin its tree first")
        writeFile path src'
      new <- hashOf path
      record new
    repinText dir src = do
      forM_ (pinsIn useLiteral src) $ \(nm, o) -> migrate st o (Just (dir, nm))
      mm <- readIORef (stMap st)
      pure (rewritePins useLiteral mm src)
    hashOf p = loadedHash p >>= either (\e -> fail ("the re-pinned module #" ++ showOld old ++ " does not load:\n" ++ e)) pure
    loadedHash p = do
      cache <- newIORef M.empty
      fmap muHash <$> loadModule cache [] p

-- what a store blob's name is to its content
data BlobName = Old | Current
  deriving (Eq)

-- An earlier hash of a module file: that hash over the AST with each use
-- normalized to name#<its old hash> (a pin's own hash, or the old hash of
-- the file an unpinned use resolves to).  Memoized before any rewrite.
legacyHash :: St -> Era -> FilePath -> IO (Either String String)
legacyHash st era path = do
  memo <- readIORef (stLegacy st)
  case M.lookup (era, path) memo of
    Just h -> pure (Right h)
    Nothing -> do
      src <- readFile path
      _ <- evaluate (length src)
      grammar <- programFor path
      case parse grammar path src of
        Left e -> pure (Left (renderParseFailure path src e))
        Right tops -> do
          let uses = [(a, s) | TUse a s <- tops]
          deps <- forM uses $ \(a, spec) -> do
            let (nm, want) = specParts spec
            case pinForm want of
              PinLegacy h | era == Fnv -> pure (Right (a, h))
              PinB3 h | era == Positional -> pure (Right (a, h))
              _ | null want -> do
                    let dir = takeDirectory path
                        p0 = specFile dir nm
                    here <- doesFileExist p0
                    hit <- if here then Just <$> canonicalizePath p0 else beyondImporter dir nm >>= traverse canonicalizePath
                    case hit of
                      Nothing -> pure (Left ("no file for " ++ nm))
                      Just p -> fmap (\h -> (a, h)) <$> legacyHash st era p
              _ -> pure (Left ("not a pin of that hash: " ++ spec))
          case sequence deps of
            Left e -> pure (Left e)
            Right aliases -> do
              let pinned = [pinU aliases t | t <- tops]
                  h = (if era == Fnv then legacyHashAST else positionalHashAST) pinned
              modifyIORef' (stLegacy st) (M.insert (era, path) h)
              pure (Right h)
  where
    pinU aliases (TUse a spec) =
      let (nm, _) = specParts spec
       in TUse a (nm ++ "#" ++ maybe "?" id (lookup a aliases))
    pinU _ t = t

-- A literal holding a pin at the head of a text, and the text after its
-- closing quote.
type Literal = String -> Maybe (String, String)

-- The pins in a source text: (name, digits) of each `"name#hash"`.
pinsIn :: Literal -> String -> [(String, String)]
pinsIn literal = go
  where
    go [] = []
    go t@(_ : rest)
      | Just (lit, after) <- literal t =
          let (nm, h) = specParts lit
           in [(nm, d) | Just d <- [pinDigits h]] ++ go after
      | otherwise = go rest

-- Rewrite every pin whose hash moved; every other byte is kept.
rewritePins :: Literal -> M.Map String String -> String -> String
rewritePins literal m = go
  where
    go [] = []
    go t@(c : rest)
      | Just (lit, after) <- literal t,
        (nm, h) <- specParts lit,
        Just old <- pinDigits h,
        Just new <- M.lookup old m,
        new /= old =
          let prefixLen = length t - length after - length lit - 1
           in take prefixLen t ++ nm ++ "#" ++ showModuleHash new ++ "\"" ++ go after
      | otherwise = c : go rest

-- `use` + blanks + "literal"
useLiteral :: Literal
useLiteral t
  | "use" `isPrefixOf` t = quoted (dropWhile (`elem` " \t") (drop 3 t))
  | otherwise = Nothing

-- "vX.Y#hash", a dependency in fpr.toml
versionLiteral :: Literal
versionLiteral t = case quoted t of
  Just (lit@('v' : _), rest) | '#' `elem` lit -> Just (lit, rest)
  _ -> Nothing

quoted :: Literal
quoted ('"' : body) | (lit, '"' : rest) <- break (`elem` "\"\n") body = Just (lit, rest)
quoted _ = Nothing

-- The .fpr, .sol, .in and fpr.toml files under a path (a file is itself); hidden
-- directories, dist-newstyle and node_modules are skipped.
walk :: FilePath -> IO [FilePath]
walk p = do
  isDir <- doesDirectoryExist p
  if not isDir
    then pure [p | wanted p]
    else do
      names <- sort <$> listDirectory p
      let keep n = not ("." `isPrefixOf` n) && n `notElem` ["dist-newstyle", "node_modules"]
      concat <$> mapM (walk . (p </>)) (filter keep names)
  where
    wanted f = takeExtension f `elem` [".fpr", ".sol", ".in"] || takeFileName f == "fpr.toml"

