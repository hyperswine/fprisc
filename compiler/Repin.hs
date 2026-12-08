{-# LANGUAGE ScopedTypeVariables #-}
-- fpr repin: move a tree from the pre-1.0 module hash (FNV-1a-64, 16 hex
-- digits) to the 1.0 one (BLAKE3, `b3:` and 32 hex digits).
--
-- Run from the directory that holds .fpr (or the tree's root).  It
--   * gives every committed blob .fpr/store/<16hex>.fpr its BLAKE3 name
--     (b3-<32hex>.fpr), re-pinning the blob's own uses first;
--   * rewrites every `use "name#<16hex>"` in the .fpr, .sol and .in files
--     under the given paths (default: the current directory) to
--     `use "name#b3:<32hex>"`;
--   * rewrites .fpr/versions.db;
--   * removes the migrated 16-hex blobs from the local store.
--
-- An old pin is located as the store blob of that name in this tree, else
-- the scratch file the spec names when its old hash matches, else the blob
-- in the toolchain home's store.  The old hash of a file is
-- recomputed exactly as before 1.0 (Modules.legacyHashAST over the
-- pin-normalized AST), so a pin is only ever mapped to the module it named.
-- The new hash is the one `fpr` computes when it loads the re-pinned module.
module Repin (repinMain) where

import Control.Exception (SomeException, evaluate, fromException, onException, throwIO, try)
import Control.Monad (forM, forM_, unless, when)

import Data.IORef
import Data.List (isPrefixOf, nub, sort)
import qualified Data.Map.Strict as M
import System.Directory
import System.Exit (ExitCode, exitFailure)
import System.FilePath
import System.IO (hPutStrLn, stderr)
import Text.Megaparsec (errorBundlePretty, parse)

import Blake3 (PinForm (..), pinForm, showModuleHash, storeBlobName)
import Frontend.ProjectProfile (programFor)
import Frontend.Syntax (STop (..))
import Home (beyondImporter, underHome)
import Modules (ModUnit (..), legacyHashAST, loadModule, specFile, specParts)

data St = St
  { stMap :: IORef (M.Map String String),        -- old16 -> new 32 hex
    stLegacy :: IORef (M.Map FilePath String),   -- canonical path -> old hash
    stOldBlobs :: IORef [FilePath],              -- local 16-hex blobs migrated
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
    usage = "usage: fpr repin [PATH ...]   re-pin a tree's pre-1.0 (16-hex FNV) module hashes as #b3: BLAKE3 (default PATH: .)"

run :: St -> [FilePath] -> IO ()
run st roots = do
  files <- concat <$> mapM walk roots
  -- every module's old hash is taken first, while every file still reads
  -- as before
  forM_ [f | f <- files, takeExtension f == ".fpr"] $ \f -> canonicalizePath f >>= legacyHash st
  storeOk <- doesDirectoryExist storeDir
  blobs <- if storeOk then sort . map dropExtension . filter isOldBlob <$> listDirectory storeDir else pure []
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
          es <- fmap concat $ forM (oldPins src) $ \(nm, old) ->
            map (\e -> f ++ ": " ++ nm ++ "#" ++ old ++ ": " ++ e) <$> attempt (migrate st old (Just (takeDirectory f, nm)))
          m <- readIORef (stMap st)
          let src' = rewritePins m src
          when (src' /= src) $ writeFile f src' >> modifyIORef' changed (f :)
          pure es
        after <- M.size <$> readIORef (stMap st)
        if after > before then pass else pure (blobErrs, nub fileErrs)
  (blobErrs, errs) <- pass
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
  -- 4. the migrated 16-hex blobs go
  olds <- readIORef (stOldBlobs st)
  mapM_ removeFile (nub olds)
  m <- readIORef (stMap st)
  n <- length . nub <$> readIORef changed
  putStrLn
    ( "repin: " ++ show (M.size m) ++ " module hash(es) re-pinned as #b3:, "
        ++ show n ++ " file(s) rewritten, "
        ++ show (length (nub olds)) ++ " store blob(s) renamed"
        ++ (if dbOk then ", " ++ versionsDb ++ " (" ++ show dbLines ++ " line(s))" else "")
    )
  forM_ (M.toList m) $ \(o, h) -> putStrLn ("  #" ++ o ++ " -> #" ++ showModuleHash h)
  unless (M.null retired && null gone) $ do
    putStrLn ("repin: " ++ show (M.size retired) ++ " store blob(s) retired (they do not load; kept as 16-hex blobs; " ++ show (length gone) ++ " versions.db line(s) moved to .fpr/versions.retired):")
    forM_ (M.toList retired) $ \(b, e) -> putStrLn ("  #" ++ b ++ ": " ++ firstLine e)
  where
    isOldBlob b = takeExtension b == ".fpr" && isLegacy (dropExtension b)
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

isLegacy :: String -> Bool
isLegacy h = case pinForm h of PinLegacy _ -> True; _ -> False

-- The new hash of the module an old pin names; the hint is the importer's
-- directory and the spec's name, for the scratch-file lookup.
migrate :: St -> String -> Maybe (FilePath, String) -> IO String
migrate st old hint = do
  m <- readIORef (stMap st)
  case M.lookup old m of
    Just new -> pure new
    Nothing -> do
      scratch <- case hint of
        Nothing -> pure Nothing
        Just (dir, nm) -> do
          let p0 = specFile dir nm
          here <- doesFileExist p0
          hit <- if here then Just <$> canonicalizePath p0 else beyondImporter dir nm >>= traverse canonicalizePath
          case hit of
            Nothing -> pure Nothing
            Just p -> do
              lh <- legacyHash st p
              pure (if lh == Right old then Just p else Nothing)
      let localBlob = storeDir </> (old ++ ".fpr")
      local <- doesFileExist localBlob
      home <- if local then pure Nothing else underHome localBlob
      -- this tree's blob first: it is the committed copy (the same tree
      -- as a matching scratch file), and it must move to its b3 name
      case (scratch, local, home) of
        (_, True, _) -> fromBlob localBlob True
        (Just p, _, _) -> fromScratch p
        (_, _, Just hp) -> fromBlob hp False
        _ ->
          fail
            ( "no module has the pre-1.0 hash #" ++ old
                ++ maybe "" (\(d, nm) -> " (pinned as " ++ nm ++ " under " ++ d ++ ")") hint
                ++ ": neither the scratch file nor .fpr/store/" ++ old ++ ".fpr"
            )
  where
    record new = modifyIORef' (stMap st) (M.insert old new) >> pure new
    -- a committed blob: re-pin its uses, load it under its new pins, store it
    -- as b3-<new>.fpr
    fromBlob path isLocal = do
      src <- readFile path
      _ <- evaluate (length src)
      _ <- legacyHash st =<< canonicalizePath path
      src' <- repinText (takeDirectory path) src
      let tmp = storeDir </> ("repin-" ++ old ++ ".fpr")
      createDirectoryIfMissing True storeDir
      writeFile tmp src'
      new <- hashOf tmp `onException` removeFile tmp
      removeFile tmp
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
          fail (path ++ " (pinned as #" ++ old ++ ") has pre-1.0 pins of its own and is outside the paths being re-pinned: repin its tree first")
        writeFile path src'
      new <- hashOf path
      record new
    repinText dir src = do
      forM_ (oldPins src) $ \(nm, o) -> migrate st o (Just (dir, nm))
      mm <- readIORef (stMap st)
      pure (rewritePins mm src)
    hashOf p = do
      cache <- newIORef M.empty
      r <- loadModule cache [] p
      case r of
        Right mu -> pure (muHash mu)
        Left e -> fail ("the re-pinned module #" ++ old ++ " does not load:\n" ++ e)

-- The pre-1.0 hash of a module file: FNV-1a-64 over the AST with each use
-- normalized to name#<its old hash> (a pin's own hash, or the old hash of
-- the file an unpinned use resolves to).  Memoized before any rewrite.
legacyHash :: St -> FilePath -> IO (Either String String)
legacyHash st path = do
  memo <- readIORef (stLegacy st)
  case M.lookup path memo of
    Just h -> pure (Right h)
    Nothing -> do
      src <- readFile path
      _ <- evaluate (length src)
      grammar <- programFor path
      case parse grammar path src of
        Left e -> pure (Left (errorBundlePretty e))
        Right tops -> do
          let uses = [(a, s) | TUse a s <- tops]
          deps <- forM uses $ \(a, spec) -> do
            let (nm, want) = specParts spec
            case pinForm want of
              PinLegacy h -> pure (Right (a, h))
              _ | null want -> do
                    let dir = takeDirectory path
                        p0 = specFile dir nm
                    here <- doesFileExist p0
                    hit <- if here then Just <$> canonicalizePath p0 else beyondImporter dir nm >>= traverse canonicalizePath
                    case hit of
                      Nothing -> pure (Left ("no file for " ++ nm))
                      Just p -> fmap (\h -> (a, h)) <$> legacyHash st p
              _ -> pure (Left ("not a pre-1.0 pin: " ++ spec))
          case sequence deps of
            Left e -> pure (Left e)
            Right aliases -> do
              let pinned = [pinU aliases t | t <- tops]
                  h = legacyHashAST pinned
              modifyIORef' (stLegacy st) (M.insert path h)
              pure (Right h)
  where
    pinU aliases (TUse a spec) =
      let (nm, _) = specParts spec
       in TUse a (nm ++ "#" ++ maybe "?" id (lookup a aliases))
    pinU _ t = t

-- The old pins in a source text: (name, 16 hex) of each `use "name#hex"`.
oldPins :: String -> [(String, String)]
oldPins = go
  where
    go [] = []
    go t@(_ : rest)
      | Just (lit, after) <- useLiteral t =
          let (nm, h) = specParts lit
           in [(nm, h) | isLegacy h] ++ go after
      | otherwise = go rest

-- Rewrite every `use "name#<old>"` whose old hash is mapped; every other
-- byte is kept.
rewritePins :: M.Map String String -> String -> String
rewritePins m = go
  where
    go [] = []
    go t@(c : rest)
      | Just (lit, after) <- useLiteral t,
        (nm, h) <- specParts lit,
        isLegacy h,
        Just new <- M.lookup h m =
          let prefixLen = length t - length after - length lit - 1
           in take prefixLen t ++ nm ++ "#" ++ showModuleHash new ++ "\"" ++ go after
      | otherwise = c : go rest

-- `use` + blanks + "literal": the literal and the text after its closing quote.
useLiteral :: String -> Maybe (String, String)
useLiteral t
  | "use" `isPrefixOf` t,
    (_, after) <- span (`elem` " \t") (drop 3 t),
    ('"' : body) <- after,
    (lit, '"' : rest) <- break (`elem` "\"\n") body =
      Just (lit, rest)
  | otherwise = Nothing

-- The .fpr, .sol and .in files under a path (a file is itself); hidden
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
    wanted f = takeExtension f `elem` [".fpr", ".sol", ".in"]

