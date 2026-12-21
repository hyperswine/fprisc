-- Home.hs -- where the toolchain's own files are.
--
-- `fpr` is one binary that needs three things on disk beside it: the
-- prelude (core/builtin.fpr and core/prelude.fpr), the std modules a program `use`s, and the
-- .fpr store of committed versions.  In a checkout all three sit around
-- the binary; an installed tree (`qos.py install`, the Homebrew formula)
-- keeps that layout under libexec and puts a SYMLINK on the PATH.  So
-- home is: $FPR_HOME when set, else the directory the executable really
-- lives in -- canonicalized, because on macOS getExecutablePath answers
-- with the path as invoked (the symlink), and a symlink's directory has
-- none of those files.
--
-- Callers ask two questions: `fprHome` for the root, and `underHome` for
-- "does this relative file exist below it" -- the fallback a `use` takes
-- after the importer-relative path misses.  Neither touches the resolution
-- order of anything that already resolved: a program in the tree still
-- finds "../std/mvu" first, exactly as before.
--
-- A `use` that misses beside its importer is `beyondImporter`'s: the toolchain's
-- own files, then the project's module aliases (fpr.toml [aliases], handed
-- over in FPR_ALIASES), then its installed packages (`fpr pkg`,
-- docs/2026-11-30-FPR-PKG.md), then the FPR_PATH roots.  The toolchain comes
-- first, so no package can stand in for a module the toolchain ships.  Every
-- resolver (Modules, and Build's cache keys) asks here: one that missed the
-- packages would call a program unchanged after its package changed.
module Home (fprHome, underHome, inHome, inAliases, inPackages, beyondImporter, reservedPackage, preludeParts) where

import Control.Exception (SomeException, try)
import Data.Char (isSpace)
import System.Directory (canonicalizePath, doesDirectoryExist, doesFileExist)
import System.Environment (getExecutablePath, lookupEnv)
import System.FilePath (splitDirectories, takeDirectory, takeExtension, takeFileName, splitSearchPath, (</>))

-- The files a prelude is made of, in load order. The Base prelude
-- (core/prelude.fpr) comes after the builtin profile's prelude beside it
-- (core/builtin.fpr), so `--prelude=.../core/prelude.fpr` still names the
-- whole Base prelude; a file of any other name, or a prelude.fpr with no
-- builtin.fpr beside it (a toolchain from before the split), is whole.
-- Frontend.Normalize.mergePreludeParts joins what they parse to.
preludeParts :: FilePath -> IO [FilePath]
preludeParts p
  | takeFileName p == "prelude.fpr" = do
      let b = takeDirectory p </> "builtin.fpr"
      has <- doesFileExist b
      pure (if has then [b, p] else [p])
  | otherwise = pure [p]

fprHome :: IO FilePath
fprHome = do
  env <- lookupEnv "FPR_HOME"
  case env of
    Just d | not (null d) -> pure d
    _ -> do
      exe <- getExecutablePath
      real <- try (canonicalizePath exe) :: IO (Either SomeException FilePath)
      pure (takeDirectory (either (const exe) id real))

-- Importer-relative lookup happens first. FPR_HOME is followed by the
-- explicitly supplied FPR_PATH roots (platform path-list separator).
underHome :: FilePath -> IO (Maybe FilePath)
underHome rel = do
  h <- fprHome
  extra <- lookupEnv "FPR_PATH"
  firstExisting [root </> rel | root <- h : maybe [] splitSearchPath extra, not (null root)]

firstExisting :: [FilePath] -> IO (Maybe FilePath)
firstExisting [] = pure Nothing
firstExisting (p:ps) = do
  ok <- doesFileExist p
  if ok then pure (Just p) else firstExisting ps

-- The module `name` (a `use` spec without its #hash) for an importer in `dir`,
-- when it is not beside the importer.  (Sol asks the same places, with its own
-- suffixes: Sol/Mod.hs.)
beyondImporter :: FilePath -> String -> IO (Maybe FilePath)
beyondImporter dir name
  | take 1 name == "/" = pure Nothing
  | otherwise = inHome file >>= orElse (inAliases [".fpr"] dir name >>= orElse (inPackages [".fpr"] dir name >>= orElse (underHome file)))
  where
    file = withExtension [".fpr"] ".fpr" name
    orElse next = maybe next (pure . Just)

-- The toolchain's own file, if it has one.
inHome :: FilePath -> IO (Maybe FilePath)
inHome file = do
  home <- fprHome
  ok <- doesFileExist (home </> file)
  pure (if ok then Just (home </> file) else Nothing)

-- A project's module aliases: fpr.toml's `[aliases] ui = "vendor/ui"` makes
-- `use "ui"` the file vendor/ui.fpr and `use "ui/button"` vendor/ui/button.fpr.
-- The project commands and the editor resolve the manifest and hand the
-- result over in FPR_ALIASES, NAME=TARGET entries in a path list; the
-- resolver itself reads no manifest.  An absolute TARGET is a file or folder
-- of the project; any other is a module name (`ui = "std/ui"`), looked for
-- where a `use` of that name is: the toolchain, the packages, the FPR_PATH
-- roots.  An alias is not looked up again in the aliases.  The toolchain's
-- own files come first (beyondImporter), so an alias cannot stand in for a
-- module it ships.
inAliases :: [String] -> FilePath -> String -> IO (Maybe FilePath)
inAliases exts dir name = do
  env <- lookupEnv "FPR_ALIASES"
  let table = [(k, drop 1 v) | entry <- maybe [] splitSearchPath env, let (k, v) = break (== '=') entry, not (null k), take 1 v == "="]
      (alias, rest) = break (== '/') name
  case lookup alias table of
    Just target | not (null target), not (any (`elem` [".", ".."]) (splitDirectories name)) -> do
      let spec = if null rest then target else target </> drop 1 rest
          files = [withExtension exts e spec | e <- exts]
      if take 1 target == "/"
        then firstExisting files
        else firstJust (map inHome files ++ [inPackages exts dir spec] ++ map underHome files)
    _ -> pure Nothing
  where
    firstJust [] = pure Nothing
    firstJust (a : as) = a >>= maybe (firstJust as) (pure . Just)

withExtension :: [String] -> String -> FilePath -> FilePath
withExtension known e f = if takeExtension f `elem` known then f else f ++ e

-- Names a package may not have: the roots of the toolchain's own modules.
reservedPackage :: String -> Bool
reservedPackage n = n `elem` ["std", "core", "sol", "runtime", "machine"]

-- The nearest ancestor `.fpr/deps/`: `pkg` is .fpr/deps/pkg/ENTRY, where ENTRY
-- is the package's .fpr-entry file, and `pkg/sub/module` a file in it.  A name
-- without one of the suffixes `exts` takes each in turn.
inPackages :: [String] -> FilePath -> String -> IO (Maybe FilePath)
inPackages exts dir name = case break (== '/') name of
  (pkg, rest)
    | null pkg || reservedPackage pkg || any (`elem` [".", ".."]) (splitDirectories name) -> pure Nothing
    | otherwise -> depsDir >>= maybe (pure Nothing) (\deps -> do
        let root = deps </> pkg
        sub <- if null rest then entryOf root pkg else pure (drop 1 rest)
        firstExisting [root </> withExtension exts e sub | e <- exts])
  where
    entryOf root pkg = do
      let marker = root </> ".fpr-entry"
      ok <- doesFileExist marker
      if ok then trim <$> readFile marker else pure pkg
    depsDir = canonicalizePath (if null dir then "." else dir) >>= up
    up d = do
      let candidate = d </> ".fpr" </> "deps"
          parent = takeDirectory d
      ok <- doesDirectoryExist candidate
      if ok then pure (Just candidate) else if parent == d then pure Nothing else up parent
    trim = f . f where f = reverse . dropWhile isSpace
