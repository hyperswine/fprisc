-- Pkg.hs -- `fpr pkg`: static-registry, source-only package manager for FP-RISC
-- (docs/2026-11-30-FPR-PKG.md).
--
--   fpr pkg add NAME[@VERSION] [--registry=PATH_OR_URL]
--   fpr pkg install [--registry=PATH_OR_URL]
--   fpr pkg list
--   fpr pkg remove NAME
--   fpr pkg pack NAME VERSION ENTRY [--min-fpr=VER] [--out=DIR]
--
-- Decoupled from `fpr` releases via versioned schemas (`schema = 1` in
-- `index/<name>.json`, `lock = 1` in `fpr-pkg.lock`), SemVer `min_fpr` checks,
-- and a configurable registry (`--registry=...` or `FPR_REGISTRY`).
module Pkg
  ( pkgMain,
  )
where

import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, SomeException, try)
import Control.Monad (forM, forM_, unless, when)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as B8
import Data.Char (isAsciiLower, isAsciiUpper, isControl, isDigit, isOctDigit, isSpace)
import Data.List (intercalate, isPrefixOf, isSuffixOf, sortBy)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..), comparing)
import Home (reservedPackage)
import qualified Project
import System.Directory
  ( XdgDirectory (..),
    canonicalizePath,
    copyFile,
    createDirectory,
    createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    getCurrentDirectory,
    getXdgDirectory,
    removePathForcibly,
    renameDirectory,
    renameFile,
  )
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (ReadMode), hPutStrLn, hSetBinaryMode, stderr, withBinaryFile)
import System.IO.Error (isAlreadyExistsError)
import System.Posix.Process (getProcessID)
import System.Process (CreateProcess (..), StdStream (..), proc, readProcessWithExitCode, waitForProcess, withCreateProcess)
import Text.Read (readMaybe)

supportedIndexSchema :: Int
supportedIndexSchema = 1

supportedLockFormat :: Int
supportedLockFormat = 1

lockFileName :: FilePath
-- not `fpr.lock`: that is the pin set of committed versions (fpr commit)
lockFileName = "fpr-pkg.lock"

-- ---- Entry point -----------------------------------------------------------

pkgMain :: String -> [String] -> IO ()
pkgMain version args = case args of
  ("add" : rest) -> cmdAdd version rest
  ("install" : rest) -> cmdInstall version rest
  ("list" : rest) -> cmdList rest
  ("remove" : rest) -> cmdRemove rest
  ("pack" : rest) -> cmdPack version rest
  ["-h"] -> putStr pkgUsage
  ["--help"] -> putStr pkgUsage
  [] -> putStr pkgUsage
  (cmd : _) -> die ("unknown subcommand `" ++ cmd ++ "`\n" ++ pkgUsage)

pkgUsage :: String
pkgUsage =
  unlines
    [ "usage: fpr pkg <command> [args]",
      "",
      "  fpr pkg add NAME[@VERSION] [--registry=PATH_OR_URL]   add and install a package",
      "  fpr pkg install [--registry=PATH_OR_URL]              install all packages from fpr-pkg.lock",
      "  fpr pkg list                                          list locked packages",
      "  fpr pkg remove NAME                                   remove a package",
      "  fpr pkg pack NAME VERSION ENTRY [--min-fpr=VER] [--out=DIR]",
      "                                                        pack current directory into a release tarball",
      "",
      "Registry resolution: --registry=PATH_OR_URL > $FPR_REGISTRY > $XDG_DATA_HOME/fpr/registry."
    ]

die :: String -> IO a
die msg = hPutStrLn stderr ("fpr pkg: " ++ msg) >> exitWith (ExitFailure 2)

-- ---- Project root & registry helpers ---------------------------------------

findProjectRoot :: IO FilePath
findProjectRoot = do
  here <- getCurrentDirectory >>= canonicalizePath
  go here here
  where
    go fallback dir = do
      hasToml <- doesFileExist (dir </> Project.manifestFile)
      hasLock <- doesFileExist (dir </> lockFileName)
      if hasToml || hasLock
        then pure dir
        else
          let parent = takeDirectory dir
           in if parent == dir then pure fallback else go fallback parent

resolveRegistry :: Maybe String -> IO String
resolveRegistry (Just r) = pure (stripTrailingSlash r)
resolveRegistry Nothing = do
  env <- lookupEnv "FPR_REGISTRY"
  case env of
    Just r | not (null (trim r)) -> pure (stripTrailingSlash (trim r))
    _ -> do
      d <- getXdgDirectory XdgData ("fpr" </> "registry")
      pure (stripTrailingSlash d)

stripTrailingSlash :: String -> String
stripTrailingSlash s =
  if length s > 1 && "/" `isSuffixOf` s then stripTrailingSlash (init s) else s

-- Everything an index, a lock file or an archive names becomes part of a path, so
-- each is checked where it is read, not where a person typed it.
badPkgName :: String -> Maybe String
badPkgName n
  | not (validPkgName n) = Just ("invalid package name `" ++ n ++ "` (use lower-case letters, digits, - and _)")
  | reservedPackage n = Just ("the package name `" ++ n ++ "` is reserved for the toolchain's own modules")
  | otherwise = Nothing

checkName :: String -> Either String ()
checkName = maybe (Right ()) Left . badPkgName

checkVersion :: String -> Either String ()
checkVersion v = case splitOn '.' core of
  ps | length ps == 3, all number ps, all ok rest -> Right ()
  _ -> Left ("invalid version `" ++ v ++ "` (use MAJOR.MINOR.PATCH, with an optional -prerelease)")
  where
    (core, rest) = break (== '-') v
    number p = not (null p) && all isDigit p
    ok c = isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` "-."

checkSha :: String -> Either String ()
checkSha h
  | length h == 64 && all (\c -> isDigit c || c `elem` "abcdef") h = Right ()
  | otherwise = Left ("invalid sha256 `" ++ h ++ "`")

-- A path inside a package: relative, with no `..`, and no `.fpr` directory (a
-- package does not bring its own packages or store).  `./` prefixes are dropped.
insidePath :: FilePath -> Either String FilePath
insidePath p
  | "/" `isPrefixOf` p || any (\c -> c == '\\' || isControl c) p || null parts || any (`elem` ["..", ".fpr"]) parts =
      Left ("path `" ++ p ++ "` is not inside the package")
  | otherwise = Right (intercalate "/" parts)
  where
    parts = filter (`notElem` ["", "."]) (splitOn '/' p)

splitOn :: Char -> String -> [String]
splitOn c t = case break (== c) t of
  (a, _ : b) -> a : splitOn c b
  (a, []) -> [a]

validPkgName :: String -> Bool
validPkgName [] = False
validPkgName (c : cs) =
  isAsciiLower c && all (\x -> isAsciiLower x || isDigit x || x == '-' || x == '_') cs

-- ---- Minimal JSON parser (zero external deps) ------------------------------

data JVal
  = JObj [(String, JVal)]
  | JArr [JVal]
  | JStr String
  | JNum Int
  | JBool Bool
  | JNull
  deriving (Eq, Show)

parseJson :: String -> Either String JVal
parseJson input = do
  (v, rest) <- pVal (dropSpace input)
  if null (dropSpace rest)
    then Right v
    else Left "trailing characters after JSON value"
  where
    dropSpace = dropWhile isSpace

    pVal [] = Left "unexpected end of JSON"
    pVal ('{' : r) = pObj (dropSpace r) []
    pVal ('[' : r) = pArr (dropSpace r) []
    pVal ('"' : r) = do
      (s, r') <- pStr r
      Right (JStr s, r')
    pVal s
      | "true" `isPrefixOf` s = Right (JBool True, drop 4 s)
      | "false" `isPrefixOf` s = Right (JBool False, drop 5 s)
      | "null" `isPrefixOf` s = Right (JNull, drop 4 s)
      | otherwise = pNum s

    pNum s =
      let (neg, s1) = case s of ('-' : r) -> ("-", r); _ -> ("", s)
          (ds, r) = span isDigit s1
       in if null ds
            then Left ("expected JSON value near: " ++ take 20 s)
            else case readMaybe (neg ++ ds) of
              Just n -> Right (JNum n, r)
              Nothing -> Left ("invalid integer: " ++ neg ++ ds)

    pStr [] = Left "unterminated JSON string"
    pStr ('"' : r) = Right ("", r)
    pStr ('\\' : c : r) = do
      ch <- case c of
        '"' -> Right '"'
        '\\' -> Right '\\'
        '/' -> Right '/'
        'n' -> Right '\n'
        'r' -> Right '\r'
        't' -> Right '\t'
        _ -> Left ("unsupported JSON escape \\" ++ [c])
      (rest, r') <- pStr r
      Right (ch : rest, r')
    pStr (c : r) = do
      (rest, r') <- pStr r
      Right (c : rest, r')

    pObj ('}' : r) acc = Right (JObj (reverse acc), r)
    pObj ('"' : r) acc = do
      (k, r1) <- pStr r
      case dropSpace r1 of
        (':' : r2) -> do
          (v, r3) <- pVal (dropSpace r2)
          case dropSpace r3 of
            (',' : r4) -> pObj (dropSpace r4) ((k, v) : acc)
            ('}' : r4) -> Right (JObj (reverse ((k, v) : acc)), r4)
            other -> Left ("expected ',' or '}' in JSON object near: " ++ take 20 other)
        other -> Left ("expected ':' after JSON key near: " ++ take 20 other)
    pObj other _ = Left ("expected JSON key or '}' near: " ++ take 20 other)

    pArr (']' : r) acc = Right (JArr (reverse acc), r)
    pArr s acc = do
      (v, r1) <- pVal s
      case dropSpace r1 of
        (',' : r2) -> pArr (dropSpace r2) (v : acc)
        (']' : r2) -> Right (JArr (reverse (v : acc)), r2)
        other -> Left ("expected ',' or ']' in JSON array near: " ++ take 20 other)

jLookup :: String -> JVal -> Maybe JVal
jLookup k (JObj kvs) = lookup k kvs
jLookup _ _ = Nothing

jStr :: String -> JVal -> Either String String
jStr k obj = case jLookup k obj of
  Just (JStr s) -> Right s
  Just _ -> Left ("field `" ++ k ++ "` must be a string")
  Nothing -> Left ("missing field `" ++ k ++ "`")

jInt :: String -> JVal -> Either String Int
jInt k obj = case jLookup k obj of
  Just (JNum n) -> Right n
  Just _ -> Left ("field `" ++ k ++ "` must be an integer")
  Nothing -> Left ("missing field `" ++ k ++ "`")

-- ---- Index model -----------------------------------------------------------

data PkgRelease = PkgRelease
  { prVersion :: String,
    prUrl :: String,
    prSha256 :: String,
    prEntry :: String,
    prMinFpr :: Maybe String,
    prDeps :: [(String, String)]
  }
  deriving (Eq, Show)

data PkgIndex = PkgIndex
  { piName :: String,
    piDescription :: String,
    piVersions :: M.Map String PkgRelease
  }
  deriving (Eq, Show)

parseIndex :: String -> String -> Either String PkgIndex
parseIndex wanted text = do
  root <- parseJson text
  schema <- jInt "schema" root
  when (schema /= supportedIndexSchema) $
    Left
      ( "index schema "
          ++ show schema
          ++ " is not supported by this fpr (supports schema "
          ++ show supportedIndexSchema
          ++ "; upgrade fpr)"
      )
  name <- jStr "name" root
  when (name /= wanted) $ Left ("it describes `" ++ name ++ "`")
  let desc = case jLookup "description" root of
        Just (JStr s) -> s
        _ -> ""
  versObj <- case jLookup "versions" root of
    Just (JObj vs) -> Right vs
    _ -> Left "missing or invalid `versions` object"
  rels <- mapM (parseRelease name) versObj
  Right (PkgIndex name desc (M.fromList [(prVersion r, r) | r <- rels]))
  where
    parseRelease pkgName (ver, val) = do
      url <- jStr "url" val
      sha <- jStr "sha256" val
      checkVersion ver
      checkSha sha
      entry <- insidePath $ case jLookup "entry" val of
            Just (JStr e) | not (null e) -> e
            _ -> pkgName ++ ".fpr"
      let minFpr = case jLookup "min_fpr" val of
            Just (JStr s) | not (null s) -> Just s
            _ -> Nothing
      deps <- case jLookup "deps" val of
        Nothing -> Right []
        Just (JObj ds) ->
          mapM
            ( \(dn, dv) -> case dv of
                JStr verSpec -> do
                  checkName dn
                  unless (null verSpec) (checkVersion verSpec)
                  Right (dn, verSpec)
                _ -> Left ("dependency `" ++ dn ++ "` version must be a string")
            )
            ds
        _ -> Left "`deps` must be a JSON object"
      Right (PkgRelease ver url sha entry minFpr deps)

-- ---- Lockfile (`fpr.lock`) -------------------------------------------------

data LockedPkg = LockedPkg
  { lpName :: String,
    lpVersion :: String,
    lpUrl :: String,
    lpSha256 :: String,
    lpEntry :: String,
    lpDirect :: Bool, -- asked for by name, not only as a dependency
    lpDeps :: [(String, String)] -- version "" accepts any
  }
  deriving (Eq, Show)

readLockFile :: FilePath -> IO (M.Map String LockedPkg)
readLockFile path = do
  exists <- doesFileExist path
  if not exists
    then pure M.empty
    else do
      text <- readFile path
      case parseLockFile text of
        Left err -> die (path ++ ": " ++ err)
        Right m -> pure m

parseLockFile :: String -> Either String (M.Map String LockedPkg)
parseLockFile text = go Nothing Nothing [] (zip [1 :: Int ..] (lines text))
  where
    go mFmt cur acc [] = do
      case mFmt of
        Just f | f == supportedLockFormat -> Right ()
        Just f -> Left ("unsupported lock format " ++ show f ++ " (this fpr reads lock = " ++ show supportedLockFormat ++ ")")
        Nothing -> Left ("missing `lock = " ++ show supportedLockFormat ++ "` header")
      allPkgs <- case cur of
        Nothing -> Right acc
        Just (n, kvs) -> (: acc) <$> buildPkg n kvs
      Right (M.fromList [(lpName p, p) | p <- allPkgs])

    go mFmt cur acc ((ln, raw) : rest) =
      let l = trim (stripHash raw)
       in if null l
            then go mFmt cur acc rest
            else
              if "[pkg." `isPrefixOf` l && "]" `isSuffixOf` l
                then do
                  let name = trim (init (drop 5 l))
                  acc' <- case cur of
                    Nothing -> Right acc
                    Just (n, kvs) -> (: acc) <$> buildPkg n kvs
                  go mFmt (Just (name, [])) acc' rest
                else case break (== '=') l of
                  (k0, '=' : v0) ->
                    let k = trim k0
                        v = trim v0
                     in case cur of
                          Nothing
                            | k == "lock" -> case readMaybe v of
                                Just n -> go (Just n) cur acc rest
                                Nothing -> Left ("line " ++ show ln ++ ": `lock` must be an integer")
                            | otherwise -> Left ("line " ++ show ln ++ ": unexpected key `" ++ k ++ "` before [pkg.*]")
                          Just (n, kvs) -> do
                            s <- unquote ln v
                            go mFmt (Just (n, (k, s) : kvs)) acc rest
                  _ -> Left ("line " ++ show ln ++ ": expected `key = value`")

    buildPkg name kvs = do
      let req k = case lookup k kvs of
            Just v -> Right v
            Nothing -> Left ("[pkg." ++ name ++ "] missing `" ++ k ++ "`")
      ver <- req "version"
      url <- req "url"
      sha <- req "sha256"
      checkName name
      checkVersion ver
      checkSha sha
      entry <- insidePath (fromMaybe (name ++ ".fpr") (lookup "entry" kvs))
      deps <- mapM dep (words (fromMaybe "" (lookup "deps" kvs)))
      Right (LockedPkg name ver url sha entry (lookup "direct" kvs == Just "true") deps)

    dep w = do
      let (n, v) = drop 1 <$> break (== '@') w
      checkName n
      unless (null v) (checkVersion v)
      Right (n, v)

    unquote ln s = maybe (Left ("line " ++ show ln ++ ": expected quoted string")) Right (readMaybe s)

    -- a comment is a whole line: a url may hold a `#`
    stripHash l = if "#" `isPrefixOf` trim l then "" else l

renderLockFile :: M.Map String LockedPkg -> String
renderLockFile m =
  unlines $
    [ "# " ++ lockFileName ++ " -- generated by `fpr pkg` (commit this file to version control)",
      "lock = " ++ show supportedLockFormat
    ]
      ++ concatMap renderOne (M.elems m)
  where
    renderOne p =
      [ "",
        "[pkg." ++ lpName p ++ "]",
        "version = " ++ show (lpVersion p),
        "url = " ++ show (lpUrl p),
        "sha256 = " ++ show (lpSha256 p),
        "entry = " ++ show (lpEntry p)
      ]
        ++ ["direct = \"true\"" | lpDirect p]
        ++ ["deps = " ++ show (unwords [n ++ "@" ++ v | (n, v) <- lpDeps p]) | not (null (lpDeps p))]

-- ---- Fetching, SHA-256 verification, caching, extraction -------------------

writeLock :: FilePath -> M.Map String LockedPkg -> IO ()
writeLock root m = do
  let tmp = root </> (lockFileName ++ ".tmp")
  writeFile tmp (renderLockFile m)
  renameFile tmp (root </> lockFileName)

fetchText :: String -> IO (Either String String)
fetchText uri
  | "http://" `isPrefixOf` uri || "https://" `isPrefixOf` uri = do
      r <- try (readProcessWithExitCode "curl" ["-fsSL", uri] "") :: IO (Either SomeException (ExitCode, String, String))
      pure $ case r of
        Right (ExitSuccess, out, _) -> Right out
        Right (_, _, err) -> Left ("curl failed for " ++ uri ++ ": " ++ trim err)
        Left e -> Left ("failed to run curl: " ++ show e)
  | "file://" `isPrefixOf` uri = readLocal (drop 7 uri)
  | otherwise = readLocal uri
  where
    readLocal p = do
      ok <- doesFileExist p
      if ok
        then Right <$> readFile p
        else pure (Left ("file not found: " ++ p))

fetchFileTo :: String -> FilePath -> IO (Either String ())
fetchFileTo uri dest
  | "http://" `isPrefixOf` uri || "https://" `isPrefixOf` uri = do
      createDirectoryIfMissing True (takeDirectory dest)
      r <- try (readProcessWithExitCode "curl" ["-fsSL", "-o", dest, uri] "") :: IO (Either SomeException (ExitCode, String, String))
      pure $ case r of
        Right (ExitSuccess, _, _) -> Right ()
        Right (_, _, err) -> Left ("curl failed for " ++ uri ++ ": " ++ trim err)
        Left e -> Left ("failed to run curl: " ++ show e)
  | "file://" `isPrefixOf` uri = copyLocal (drop 7 uri)
  | otherwise = copyLocal uri
  where
    copyLocal p = do
      ok <- doesFileExist p
      if ok
        then do
          createDirectoryIfMissing True (takeDirectory dest)
          copyFile p dest
          pure (Right ())
        else pure (Left ("archive not found: " ++ p))

sha256File :: FilePath -> IO (Either String String)
sha256File path = do
  r1 <- try (readProcessWithExitCode "shasum" ["-a", "256", path] "") :: IO (Either SomeException (ExitCode, String, String))
  case r1 of
    Right (ExitSuccess, out, _) | (h : _) <- words out, length h == 64 -> pure (Right h)
    _ -> do
      r2 <- try (readProcessWithExitCode "sha256sum" [path] "") :: IO (Either SomeException (ExitCode, String, String))
      pure $ case r2 of
        Right (ExitSuccess, out, _) | (h : _) <- words out, length h == 64 -> Right h
        _ -> Left "could not compute sha256 (neither `shasum` nor `sha256sum` succeeded)"

pkgCacheDir :: IO FilePath
pkgCacheDir = do
  c <- getXdgDirectory XdgCache "fpr"
  let d = c </> "pkgs"
  createDirectoryIfMissing True d
  pure d

-- The verified archive, from the cache or fetched.  Only a verified archive is
-- ever in the cache; one that no longer matches is fetched again.
cachedArchive :: LockedPkg -> IO FilePath
cachedArchive lp = do
  cache <- pkgCacheDir
  let tarPath = cache </> (lpSha256 lp ++ ".tar.gz")
      what = lpName lp ++ "@" ++ lpVersion lp
  have <- doesFileExist tarPath
  good <- if have then (== Right (lpSha256 lp)) <$> sha256File tarPath else pure False
  if good then pure tarPath else do
    tmp <- freshDir cache "fetch"
    let part = tmp </> "archive"
        stop msg = removePathForcibly tmp >> die msg
    fetchFileTo (lpUrl lp) part >>= either (\e -> stop ("could not fetch " ++ what ++ ": " ++ e)) pure
    actual <- sha256File part >>= either stop pure
    when (actual /= lpSha256 lp) $
      stop ("sha256 mismatch for " ++ what ++ ":\n  expected " ++ lpSha256 lp ++ "\n  actual   " ++ actual)
    renameFile part tarPath
    removePathForcibly tmp
    pure tarPath

-- Install into .fpr/deps/NAME.  The files are written to a fresh directory beside
-- it and moved in whole, so a failure leaves the installed version as it was.
materializePkg :: FilePath -> LockedPkg -> IO ()
materializePkg root lp = do
  tarPath <- cachedArchive lp
  let what = lpName lp ++ "@" ++ lpVersion lp
  files <- readArchive tarPath >>= either (\e -> die (what ++ ": " ++ e)) pure
  let entryFile = if ".fpr" `isSuffixOf` lpEntry lp then lpEntry lp else lpEntry lp ++ ".fpr"
  unless (entryFile `elem` map fst files) $ die (what ++ ": its archive has no entry `" ++ entryFile ++ "`")
  let depsDir = root </> ".fpr" </> "deps"
      destDir = depsDir </> lpName lp
  createDirectoryIfMissing True depsDir
  tmp <- freshDir (root </> ".fpr") "pkg"
  r <- try $ do
    forM_ files $ \(p, bytes) -> do
      createDirectoryIfMissing True (takeDirectory (tmp </> p))
      B.writeFile (tmp </> p) bytes
    writeFile (tmp </> ".fpr-entry") (lpEntry lp ++ "\n")
    removePathForcibly destDir
    renameDirectory tmp destDir
  case r of
    Right () -> pure ()
    Left e -> removePathForcibly tmp >> die (what ++ ": could not install: " ++ show (e :: SomeException))

-- A new directory in `dir`, ours alone.
freshDir :: FilePath -> String -> IO FilePath
freshDir dir label = createDirectoryIfMissing True dir >> go (0 :: Int)
  where
    go n = do
      pid <- getProcessID
      let d = dir </> ("." ++ label ++ "-" ++ show pid ++ "-" ++ show n)
      r <- try (createDirectory d) :: IO (Either IOException ())
      case r of
        Right () -> pure d
        Left e | isAlreadyExistsError e -> go (n + 1)
        Left e -> die ("cannot create " ++ d ++ ": " ++ show e)

-- ---- The archive (a gzipped tar) ---------------------------------------------

-- Read here rather than unpacked by `tar`: a package is plain files in plain
-- directories, so links, devices, paths that leave the package and the other
-- formats a `tar` accepts by guessing (bsdtar reads mtree text, which can name
-- any file on this machine) are refused, and nothing is written before the whole
-- archive has been read.
readArchive :: FilePath -> IO (Either String [(FilePath, B.ByteString)])
readArchive path = do
  r <- try gunzip :: IO (Either SomeException (ExitCode, B.ByteString, String))
  pure $ case r of
    Right (ExitSuccess, out, _) -> readTar out
    Right (_, _, err) -> Left ("not a gzip archive: " ++ trim err)
    Left e -> Left ("failed to run gzip: " ++ show e)
  where
    gunzip = withBinaryFile path ReadMode $ \h ->
      withCreateProcess (proc "gzip" ["-dc"]) {std_in = UseHandle h, std_out = CreatePipe, std_err = CreatePipe} $ \_ mo me ph ->
        case (mo, me) of
          (Just o, Just e) -> do
            hSetBinaryMode o True
            errVar <- newEmptyMVar
            _ <- forkIO (B.hGetContents e >>= putMVar errVar)
            out <- B.hGetContents o
            err <- takeMVar errVar
            code <- waitForProcess ph
            pure (code, out, B8.unpack err)
          _ -> ioError (userError "no pipes")

readTar :: B.ByteString -> Either String [(FilePath, B.ByteString)]
readTar = go Nothing M.empty
  where
    go long acc bs
      | B.length h < 512 = Left "truncated tar archive"
      | B.all (== 0) h = Right (M.toList acc)
      | otherwise = do
          size <- octal "size" (field 124 12)
          sumOf <- octal "checksum" (field 148 8)
          when (sumOf /= sum (map fromIntegral (B.unpack (B.concat [B.take 148 h, B8.replicate 8 ' ', B.drop 156 h])))) $
            Left "not a tar archive (bad header checksum)"
          let body = B.take size (B.drop 512 bs)
              next = B.drop (512 + (size + 511) `div` 512 * 512) bs
          when (B.length body < size) $ Left "truncated tar archive"
          name <- maybe (text (headerName h)) Right long
          case B8.index h 156 of
            t | t `elem` "0\0" -> do
                  p <- insidePath name
                  when (M.member p acc) $ Left ("`" ++ p ++ "` is in the archive twice")
                  go Nothing (M.insert p body acc) next
            '5' | null (filter (`notElem` ["", "."]) (splitOn '/' name)) && not ("/" `isPrefixOf` name) -> go Nothing acc next
                | otherwise -> insidePath name >> go Nothing acc next
            'g' -> go long acc next
            'x' -> do
              kvs <- paxRecords body
              when (any ((== "size") . fst) kvs) $ Left "a pax `size` record is not supported"
              l <- traverse text (lookup "path" kvs)
              go (maybe long Just l) acc next
            'L' -> text (B.takeWhile (/= 0) body) >>= \l -> go (Just l) acc next
            '1' -> Left ("`" ++ name ++ "` is a hard link: a package holds plain files only")
            '2' -> Left ("`" ++ name ++ "` is a symbolic link: a package holds plain files only")
            t -> Left ("`" ++ name ++ "` has tar entry type " ++ show t ++ ": a package holds plain files only")
      where
        h = B.take 512 bs
        field o n = B.take n (B.drop o h)
    headerName h =
      let cstr o n = B.takeWhile (/= 0) (B.take n (B.drop o h))
          posix = B.take 6 (B.drop 257 h) == B8.pack "ustar\0"
          prefix = if posix then cstr 345 155 else B.empty
       in if B.null prefix then cstr 0 100 else B.concat [prefix, B8.pack "/", cstr 0 100]
    octal what f =
      let ds = B8.unpack (B8.takeWhile isOctDigit (B8.dropWhile (== ' ') f))
          rest = B8.dropWhile isOctDigit (B8.dropWhile (== ' ') f)
       in if B8.all (`elem` " \0") rest && not (null ds)
            then Right (foldl (\n d -> n * 8 + fromEnum d - fromEnum '0') 0 ds)
            else Left ("not a tar archive (bad " ++ what ++ " field)")
    text b = either (const (Left "a path in the archive is not UTF-8")) (Right . T.unpack) (TE.decodeUtf8' b)
    paxRecords b
      | B.null b = Right []
      | otherwise = case B8.readInt b of
          Just (n, r)
            | n > B.length b - B.length r + 1, n <= B.length b, Just (' ', _) <- B8.uncons r ->
                let rec = B.take (n - (B.length b - B.length r) - 1) (B.drop 1 r)
                    (k, v) = B8.break (== '=') rec
                 in ((B8.unpack k, B8.dropWhileEnd (== '\n') (B.drop 1 v)) :) <$> paxRecords (B.drop n b)
          _ -> Left "malformed pax header"

-- ---- SemVer comparison -----------------------------------------------------

cmpSemVer :: String -> String -> Ordering
cmpSemVer a b =
  case (Project.parseVersion a, Project.parseVersion b) of
    (Just va, Just vb) -> compare (pad va) (pad vb)
    _ -> compare a b
  where
    pad v = take 3 (v ++ repeat 0)

meetsMinFpr :: String -> Maybe String -> Bool
meetsMinFpr _ Nothing = True
meetsMinFpr running (Just minV) = cmpSemVer running minV /= LT

-- ---- Subcommands -----------------------------------------------------------

parseRegistryFlag :: [String] -> (Maybe String, [String])
parseRegistryFlag = go Nothing []
  where
    go reg acc [] = (reg, reverse acc)
    go _ acc (a : rest)
      | "--registry=" `isPrefixOf` a = go (Just (drop (length "--registry=") a)) acc rest
    go reg acc (a : rest) = go reg (a : acc) rest

cmdAdd :: String -> [String] -> IO ()
cmdAdd version args0 = do
  let (regFlag, args) = parseRegistryFlag args0
  spec <- case args of
    [s] -> pure s
    _ -> die "usage: fpr pkg add NAME[@VERSION] [--registry=PATH_OR_URL]"
  let (pkgName, wantVer) = case break (== '@') spec of
        (n, "") -> (n, Nothing)
        (n, '@' : v) -> (n, Just v)
        (n, _) -> (n, Nothing)
  either die pure (checkName pkgName)
  reg <- resolveRegistry regFlag
  root <- findProjectRoot
  lock0 <- readLockFile (root </> lockFileName)
  lock1 <- resolve version reg lock0 pkgName wantVer
  commitLock root lock0 lock1
  case M.lookup pkgName lock1 of
    Just lp ->
      putStrLn
        ( "added "
            ++ lpName lp
            ++ " "
            ++ lpVersion lp
            ++ " -> .fpr/deps/"
            ++ lpName lp
            ++ "  (entry: "
            ++ lpEntry lp
            ++ ")"
        )
    Nothing -> pure ()

-- Install what changed, then record it, then drop what is no longer needed.
commitLock :: FilePath -> M.Map String LockedPkg -> M.Map String LockedPkg -> IO ()
commitLock root old new = do
  forM_ (M.elems new) $ \lp -> do
    there <- doesDirectoryExist (depDir root (lpName lp))
    unless (there && M.lookup (lpName lp) old == Just lp) (materializePkg root lp)
  writeLock root new
  forM_ (M.keys (M.difference old new)) (removePathForcibly . depDir root)

depDir :: FilePath -> String -> FilePath
depDir root name = root </> ".fpr" </> "deps" </> name

-- The lock with `pkgName` at the wanted version: one version of every package,
-- which every package that depends on it accepts, or a refusal that names them.
-- A package that was only a dependency may move to what is asked for now; one
-- that was added by name does not move unless it is the one being added.
resolve :: String -> String -> M.Map String LockedPkg -> String -> Maybe String -> IO (M.Map String LockedPkg)
resolve version reg lock0 pkgName mWant = do
  top <- locate version reg pkgName mWant
  chosen <- go (M.singleton pkgName top {lpDirect = True}) [top]
  let merged = prune (M.union chosen lock0)
  case conflicts merged of
    [] -> pure merged
    cs -> die ("version conflict, nothing changed:\n" ++ intercalate "\n" cs)
  where
    go chosen [] = pure chosen
    go chosen (p : rest) = do
      new <- fmap concat $ forM (lpDeps p) $ \(n, v) -> case (M.lookup n chosen, M.lookup n lock0) of
        (Just _, _) -> pure [] -- conflicts judges it
        (_, Just l) | accepts v l || lpDirect l -> pure []
        _ -> (: []) <$> locate version reg n (if null v then Nothing else Just v)
      let fresh = M.fromList [(lpName q, q) | q <- new]
      go (M.union chosen fresh) (rest ++ M.elems (M.difference fresh chosen))

accepts :: String -> LockedPkg -> Bool
accepts v l = null v || v == lpVersion l

conflicts :: M.Map String LockedPkg -> [String]
conflicts m =
  [ "  " ++ lpName p ++ " " ++ lpVersion p ++ " needs " ++ n ++ " " ++ v ++ ", but " ++ n ++ " is at " ++ lpVersion l ++ wants n l
    | p <- M.elems m, (n, v) <- lpDeps p, Just l <- [M.lookup n m], not (accepts v l)
  ]
  where
    wants n l = case [lpName q ++ " " ++ lpVersion q | q <- M.elems m, (n', v) <- lpDeps q, n' == n, v == lpVersion l] of
      [] | lpDirect l -> " (added by name)"
      qs -> " (for " ++ intercalate ", " qs ++ ")"

-- Keep what was added by name and what that reaches.
prune :: M.Map String LockedPkg -> M.Map String LockedPkg
prune m = M.restrictKeys m (reach S.empty [lpName p | p <- M.elems m, lpDirect p])
  where
    reach seen [] = seen
    reach seen (n : ns)
      | S.member n seen = reach seen ns
      | otherwise = reach (S.insert n seen) (maybe [] (map fst . lpDeps) (M.lookup n m) ++ ns)

-- The release of `name` to lock, from the registry.
locate :: String -> String -> String -> Maybe String -> IO LockedPkg
locate version reg name mWant = do
  either die pure (checkName name)
  let idxUri = reg ++ "/index/" ++ name ++ ".json"
  raw <- fetchText idxUri >>= either (\e -> die ("cannot fetch index for `" ++ name ++ "` (" ++ idxUri ++ "): " ++ e)) pure
  idx <- either (\e -> die ("invalid index for `" ++ name ++ "`: " ++ e)) pure (parseIndex name raw)
  rel <- selectRelease version idx mWant
  unless (meetsMinFpr version (prMinFpr rel)) $
    die (name ++ " " ++ prVersion rel ++ " requires fpr >= " ++ fromMaybe "" (prMinFpr rel) ++ " (running fpr " ++ version ++ ")")
  let absolute = any (`isPrefixOf` prUrl rel) ["http://", "https://", "file://", "/"]
      url = if absolute then prUrl rel else reg ++ "/" ++ prUrl rel
  pure (LockedPkg name (prVersion rel) url (prSha256 rel) (prEntry rel) False (prDeps rel))

selectRelease :: String -> PkgIndex -> Maybe String -> IO PkgRelease
selectRelease _version idx (Just v) =
  case M.lookup v (piVersions idx) of
    Just rel -> pure rel
    Nothing ->
      die
        ( "version "
            ++ v
            ++ " of `"
            ++ piName idx
            ++ "` not found (available: "
            ++ intercalate ", " (M.keys (piVersions idx))
            ++ ")"
        )
selectRelease version idx Nothing =
  let allRels = sortBy (comparing (Down . VersionKey . prVersion)) (M.elems (piVersions idx))
      compat = filter (\r -> meetsMinFpr version (prMinFpr r)) allRels
   in case compat of
        (r : _) -> pure r
        [] -> case allRels of
          [] -> die ("package `" ++ piName idx ++ "` has no published versions")
          (latest : _) ->
            die
              ( "no version of `"
                  ++ piName idx
                  ++ "` is compatible with fpr "
                  ++ version
                  ++ " (latest "
                  ++ prVersion latest
                  ++ " requires fpr >= "
                  ++ fromMaybe "?" (prMinFpr latest)
                  ++ ")"
              )

newtype VersionKey = VersionKey String deriving (Eq)

instance Ord VersionKey where
  compare (VersionKey a) (VersionKey b) = cmpSemVer a b

cmdInstall :: String -> [String] -> IO ()
cmdInstall _version args0 = do
  let (_regFlag, args) = parseRegistryFlag args0
  unless (null args) $ die "usage: fpr pkg install"
  root <- findProjectRoot
  let lockPath = root </> lockFileName
  hasLock <- doesFileExist lockPath
  unless hasLock $ die ("no " ++ lockFileName ++ " found in " ++ root)
  lock <- readLockFile lockPath
  forM_ (M.elems lock) $ \lp -> do
    materializePkg root lp
    putStrLn ("installed " ++ lpName lp ++ " " ++ lpVersion lp ++ " -> .fpr/deps/" ++ lpName lp)
  putStrLn ("fpr pkg install: " ++ show (M.size lock) ++ " package(s) ready")

cmdList :: [String] -> IO ()
cmdList args = do
  unless (null args) $ die "usage: fpr pkg list"
  root <- findProjectRoot
  lock <- readLockFile (root </> lockFileName)
  if M.null lock
    then putStrLn "no packages locked (use `fpr pkg add NAME`)"
    else forM_ (M.elems lock) $ \lp -> do
      installed <- doesDirectoryExist (root </> ".fpr" </> "deps" </> lpName lp)
      putStrLn
        ( lpName lp
            ++ "  "
            ++ lpVersion lp
            ++ "  sha256:"
            ++ take 12 (lpSha256 lp)
            ++ "  entry="
            ++ lpEntry lp
            ++ if installed then "  [installed]" else "  [missing - run `fpr pkg install`]"
        )

cmdRemove :: [String] -> IO ()
cmdRemove args = do
  name <- case args of
    [n] -> pure n
    _ -> die "usage: fpr pkg remove NAME"
  root <- findProjectRoot
  lock <- readLockFile (root </> lockFileName)
  unless (M.member name lock) $ die ("package `" ++ name ++ "` is not in " ++ lockFileName)
  case [lpName p | p <- M.elems lock, lpName p /= name, name `elem` map fst (lpDeps p)] of
    [] -> pure ()
    qs -> die ("`" ++ name ++ "` is needed by " ++ intercalate ", " qs ++ "; remove that first")
  let lock' = prune (M.delete name lock)
  commitLock root lock lock'
  forM_ (M.keys (M.difference (M.delete name lock) lock')) $ \n -> putStrLn ("removed " ++ n ++ " (no longer needed)")
  putStrLn ("removed " ++ name)

cmdPack :: String -> [String] -> IO ()
cmdPack version args0 = do
  let (minFprFlag, outFlag, pos) = parsePackFlags Nothing Nothing [] args0
  (pkgName, pkgVer, entry) <- case pos of
    [n, v, e] -> pure (n, v, e)
    _ -> die "usage: fpr pkg pack NAME VERSION ENTRY [--min-fpr=VER] [--out=DIR]"
  either die pure (checkName pkgName >> checkVersion pkgVer)
  _ <- either die pure (insidePath entry)
  entryExists <- doesFileExist entry
  unless entryExists $ die ("entry file `" ++ entry ++ "` does not exist in current directory")
  let minFpr = fromMaybe (takeWhile (/= '-') version) minFprFlag
      tarName = pkgName ++ "-" ++ pkgVer ++ ".tar.gz"
  outDir <- case outFlag of
    Just d -> do
      createDirectoryIfMissing True d
      canonicalizePath d
    Nothing -> getCurrentDirectory
  let tarPath = outDir </> tarName
      tarArgs =
        [ "--exclude=.git",
          "--exclude=.fpr",
          "--exclude=build",
          "--exclude=dist",
          "--exclude=*.tar.gz",
          "-czf",
          tarPath,
          "."
        ]
  (ec, _, err) <- readProcessWithExitCode "tar" tarArgs ""
  when (ec /= ExitSuccess) $ die ("tar pack failed: " ++ trim err)
  -- what `add` would refuse is not published
  readArchive tarPath >>= either (\e -> removePathForcibly tarPath >> die ("cannot pack: " ++ e)) (const (pure ()))
  sha <- sha256File tarPath >>= either die pure
  let relUrl = maybe tarPath (const tarName) outFlag
      indexJson =
        unlines
          [ "{",
            "  \"schema\": " ++ show supportedIndexSchema ++ ",",
            "  \"name\": " ++ show pkgName ++ ",",
            "  \"description\": \"\",",
            "  \"versions\": {",
            "    " ++ show pkgVer ++ ": {",
            "      \"url\": " ++ show relUrl ++ ",",
            "      \"sha256\": " ++ show sha ++ ",",
            "      \"entry\": " ++ show entry ++ ",",
            "      \"min_fpr\": " ++ show minFpr ++ ",",
            "      \"deps\": {}",
            "    }",
            "  }",
            "}"
          ]
  case outFlag of
    Just _ -> do
      let idxDir = outDir </> "index"
      createDirectoryIfMissing True idxDir
      writeFile (idxDir </> (pkgName ++ ".json")) indexJson
      putStrLn ("packed " ++ tarPath)
      putStrLn ("wrote  " ++ (idxDir </> (pkgName ++ ".json")))
      putStrLn ("sha256 " ++ sha)
    Nothing -> do
      putStrLn ("packed " ++ tarPath)
      putStrLn ("sha256 " ++ sha)
      putStrLn ""
      putStr indexJson
  where
    parsePackFlags mf od acc [] = (mf, od, reverse acc)
    parsePackFlags _ od acc (a : rest)
      | "--min-fpr=" `isPrefixOf` a = parsePackFlags (Just (drop (length "--min-fpr=") a)) od acc rest
    parsePackFlags mf _ acc (a : rest)
      | "--out=" `isPrefixOf` a = parsePackFlags mf (Just (drop (length "--out=") a)) acc rest
    parsePackFlags mf od acc (a : rest) = parsePackFlags mf od (a : acc) rest

-- ---- Small utilities -------------------------------------------------------

trim :: String -> String
trim = f . f where f = reverse . dropWhile isSpace
