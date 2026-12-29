-- Pkg.hs -- `fpr pkg`: static-registry, source-only package manager for FP-RISC
-- (docs/2026-11-30-FPR-PKG.md).
--
--   fpr pkg add NAME[@VERSION] [--registry=PATH_OR_URL]
--   fpr pkg install [--registry=PATH_OR_URL]
--   fpr pkg list
--   fpr pkg remove NAME
--   fpr pkg pack NAME VERSION ENTRY [--min-fpr=VER] [--description=TEXT]
--                [--include=PATH]... [--out=DIR]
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
import Data.Char (digitToInt, isAsciiLower, isAsciiUpper, isControl, isDigit, isHexDigit, isOctDigit, isSpace)
import Data.List (intercalate, isPrefixOf, isSuffixOf, sort, sortBy)
import Diagnostic.Suggest (closest)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Maybe (fromMaybe, isJust)
import Data.Ord (Down (..), comparing)
import Home (reservedPackage)
import Numeric (showHex, showOct)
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
    listDirectory,
    pathIsSymbolicLink,
    removePathForcibly,
    renameDirectory,
    renameFile,
  )
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.FilePath (takeDirectory, takeExtension, (</>))
import System.IO (IOMode (ReadMode, WriteMode), hClose, hPutStrLn, hSetBinaryMode, stderr, withBinaryFile)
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
  (cmd : _)
    | Just near <- closest cmd ["add", "install", "list", "remove", "pack"] -> die ("unknown subcommand `" ++ cmd ++ "`. Did you mean `fpr pkg " ++ near ++ "`?")
    | otherwise -> die ("unknown subcommand `" ++ cmd ++ "`\n" ++ pkgUsage)

pkgUsage :: String
pkgUsage =
  unlines
    [ "usage: fpr pkg <command> [args]",
      "",
      "  fpr pkg add NAME[@VERSION] [--registry=PATH_OR_URL]   add and install a package",
      "  fpr pkg install [--registry=PATH_OR_URL]              install all packages from fpr-pkg.lock",
      "  fpr pkg list                                          list locked packages",
      "  fpr pkg remove NAME                                   remove a package",
      "  fpr pkg pack NAME VERSION ENTRY [--min-fpr=VER] [--description=TEXT] [--include=PATH]... [--out=DIR]",
      "                                                        pack this directory's sources (*.fpr, *.sol, README, LICENSE,",
      "                                                        and what --include names); --out=DIR adds it to a registry there",
      "",
      "Registry: --registry=R, else $FPR_REGISTRY, else " ++ defaultRegistry ++ ".",
      "R is a directory, a file:// or https:// URL, or github:OWNER/REPO[@REF]."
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

-- A registry is static files, so a GitHub repository serves as one.
defaultRegistry :: String
defaultRegistry = "github:hyperswine/fpr-registry"

-- The registry as spelled: the flag, the environment, the default.
resolveRegistry :: Maybe String -> IO String
resolveRegistry flag = do
  env <- lookupEnv "FPR_REGISTRY"
  let r = case (flag, trim <$> env) of
        (Just f, _) -> f
        (_, Just e) | not (null e) -> e
        _ -> defaultRegistry
  _ <- registryBase r
  pure (stripTrailingSlash r)

-- Where its files are: github:OWNER/REPO[@REF] is the repository's raw files.
registryBase :: String -> IO String
registryBase r
  | "github:" `isPrefixOf` r = case splitOn '/' spec of
      [owner, repo] | all word [owner, repo], all word (splitOn '/' ref) ->
        pure ("https://raw.githubusercontent.com/" ++ owner ++ "/" ++ repo ++ "/" ++ ref)
      _ -> die ("invalid registry `" ++ r ++ "` (use github:OWNER/REPO or github:OWNER/REPO@REF)")
  | otherwise = pure (stripTrailingSlash r)
  where
    (spec, at) = break (== '@') (drop 7 r)
    ref = if null at then "main" else drop 1 at
    word w = not (null w) && w `notElem` [".", ".."] && all (\c -> isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` "-_.") w

remoteRegistry :: String -> Bool
remoteRegistry r = any (`isPrefixOf` r) ["github:", "https://", "http://"]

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
  | "/" `isPrefixOf` p || any (\c -> c == '\\' || isControl c || (c >= '\xd800' && c <= '\xdfff')) p || null parts || any (`elem` ["..", ".fpr"]) parts =
      Left ("path `" ++ p ++ "` is not inside the package")
  | otherwise = Right (intercalate "/" parts)
  where
    parts = filter (`notElem` ["", "."]) (splitOn '/' p)

-- An absolute url, or a path inside the registry.
checkUrl :: String -> Either String String
checkUrl u
  | any (`isPrefixOf` u) ["https://", "http://", "file://", "/"] = Right u
  | otherwise = either (const (Left ("invalid archive url `" ++ u ++ "`"))) Right (insidePath u)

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
  | JNum String -- as written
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
      let (t, r) = span (`elem` "+-.eE0123456789") s
       in if any isDigit t then Right (JNum t, r) else Left ("expected JSON value near: " ++ take 20 s)

    hex = foldl (\n c -> n * 16 + digitToInt c) 0

    pStr [] = Left "unterminated JSON string"
    pStr ('"' : r) = Right ("", r)
    pStr ('\\' : 'u' : r)
      | (hs, r1) <- splitAt 4 r, length hs == 4, all isHexDigit hs = do
          let hi = hex hs
          case r1 of
            '\\' : 'u' : r2
              | hi >= 0xd800, hi < 0xdc00, (ls, r3) <- splitAt 4 r2, length ls == 4, all isHexDigit ls,
                lo <- hex ls, lo >= 0xdc00, lo < 0xe000 -> do
                  (rest, r') <- pStr r3
                  Right (toEnum (0x10000 + (hi - 0xd800) * 1024 + (lo - 0xdc00)) : rest, r')
            _ | hi >= 0xd800 && hi < 0xe000 -> Left "unpaired surrogate in JSON string"
            _ -> do
              (rest, r') <- pStr r1
              Right (toEnum hi : rest, r')
    pStr ('\\' : c : r) = do
      ch <- case c of
        '"' -> Right '"'
        '\\' -> Right '\\'
        '/' -> Right '/'
        'n' -> Right '\n'
        'r' -> Right '\r'
        't' -> Right '\t'
        'b' -> Right '\b'
        'f' -> Right '\f'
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
  Just (JNum t) | Just n <- readMaybe t -> Right n
  Just _ -> Left ("field `" ++ k ++ "` must be an integer")
  Nothing -> Left ("missing field `" ++ k ++ "`")

renderJson :: JVal -> String
renderJson = go ""
  where
    go ind v = case v of
      JObj [] -> "{}"
      JObj kvs -> "{\n" ++ intercalate ",\n" [deeper ++ str k ++ ": " ++ go deeper x | (k, x) <- kvs] ++ "\n" ++ ind ++ "}"
      JArr xs -> "[" ++ intercalate ", " (map (go ind) xs) ++ "]"
      JStr s -> str s
      JNum n -> n
      JBool b -> if b then "true" else "false"
      JNull -> "null"
      where
        deeper = ind ++ "  "
    str s = "\"" ++ concatMap esc s ++ "\""
    esc c
      | c `elem` "\"\\" = ['\\', c]
      | isControl c || c > '~' = concatMap (\u -> "\\u" ++ replicate (4 - length (showHex u "")) '0' ++ showHex u "") (utf16 (fromEnum c))
      | otherwise = [c]
    utf16 n
      | n >= 0x10000 = let m = n - 0x10000 in [0xd800 + m `div` 1024, 0xdc00 + m `mod` 1024]
      | otherwise = [n]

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
      url <- jStr "url" val >>= checkUrl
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
    lpDeps :: [(String, String)], -- version "" accepts any
    lpMinFpr :: Maybe String,
    lpRegistry :: Maybe String -- where a relative url is; a local registry is not recorded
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
      url <- req "url" >>= checkUrl
      sha <- req "sha256"
      checkName name
      checkVersion ver
      checkSha sha
      entry <- insidePath (fromMaybe (name ++ ".fpr") (lookup "entry" kvs))
      deps <- mapM dep (words (fromMaybe "" (lookup "deps" kvs)))
      Right (LockedPkg name ver url sha entry (lookup "direct" kvs == Just "true") deps (lookup "min_fpr" kvs) (lookup "registry" kvs))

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
        ++ ["registry = " ++ show r | Just r <- [lpRegistry p]]
        ++ ["min_fpr = " ++ show v | Just v <- [lpMinFpr p]]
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
cachedArchive :: Maybe String -> LockedPkg -> IO FilePath
cachedArchive regFlag lp = do
  cache <- pkgCacheDir
  let tarPath = cache </> (lpSha256 lp ++ ".tar.gz")
      what = lpName lp ++ "@" ++ lpVersion lp
  have <- doesFileExist tarPath
  good <- if have then (== Right (lpSha256 lp)) <$> sha256File tarPath else pure False
  if good then pure tarPath else do
    tmp <- freshDir cache "fetch"
    let part = tmp </> "archive"
        stop msg = removePathForcibly tmp >> die msg
    url <- archiveUrl regFlag lp
    fetchFileTo url part >>= either (\e -> stop ("could not fetch " ++ what ++ ": " ++ e)) pure
    actual <- sha256File part >>= either stop pure
    when (actual /= lpSha256 lp) $
      stop ("sha256 mismatch for " ++ what ++ ":\n  expected " ++ lpSha256 lp ++ "\n  actual   " ++ actual)
    renameFile part tarPath
    removePathForcibly tmp
    pure tarPath

-- A relative url is in --registry's registry, else the one the lock records, else
-- the one in effect: a lock made from a local registry names no machine's paths.
archiveUrl :: Maybe String -> LockedPkg -> IO String
archiveUrl regFlag lp
  | any (`isPrefixOf` lpUrl lp) ["http://", "https://", "file://", "/"] = pure (lpUrl lp)
  | otherwise = do
      reg <- maybe (maybe (resolveRegistry Nothing) pure (lpRegistry lp)) (resolveRegistry . Just) regFlag
      base <- registryBase reg
      pure (base ++ "/" ++ lpUrl lp)

entryFile :: LockedPkg -> FilePath
entryFile lp = if takeExtension (lpEntry lp) `elem` [".fpr", ".sol"] then lpEntry lp else lpEntry lp ++ ".fpr"

-- Install into .fpr/deps/NAME.  The files are written to a fresh directory beside
-- it and moved in whole, so a failure leaves the installed version as it was.
materializePkg :: Maybe String -> FilePath -> LockedPkg -> IO ()
materializePkg regFlag root lp = do
  tarPath <- cachedArchive regFlag lp
  let what = lpName lp ++ "@" ++ lpVersion lp
  files <- readArchive tarPath >>= either (\e -> die (what ++ ": " ++ e)) pure
  unless (entryFile lp `elem` map fst files) $ die (what ++ ": its archive has no entry `" ++ entryFile lp ++ "`")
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
  commitLock regFlag root lock0 lock1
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
commitLock :: Maybe String -> FilePath -> M.Map String LockedPkg -> M.Map String LockedPkg -> IO ()
commitLock regFlag root old new = do
  forM_ (M.elems new) $ \lp -> do
    there <- doesDirectoryExist (depDir root (lpName lp))
    unless (there && M.lookup (lpName lp) old == Just lp) (materializePkg regFlag root lp)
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
  base <- registryBase reg
  let idxUri = base ++ "/index/" ++ name ++ ".json"
  raw <- fetchText idxUri >>= either (\e -> die ("cannot fetch index for `" ++ name ++ "` (" ++ idxUri ++ "): " ++ e)) pure
  idx <- either (\e -> die ("invalid index for `" ++ name ++ "`: " ++ e)) pure (parseIndex name raw)
  rel <- selectRelease version idx mWant
  unless (meetsMinFpr version (prMinFpr rel)) $
    die (name ++ " " ++ prVersion rel ++ " requires fpr >= " ++ fromMaybe "" (prMinFpr rel) ++ " (running fpr " ++ version ++ ")")
  let registry = if remoteRegistry reg then Just reg else Nothing
  pure (LockedPkg name (prVersion rel) (prUrl rel) (prSha256 rel) (prEntry rel) False (prDeps rel) (prMinFpr rel) registry)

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
  -- a prerelease is chosen only by name
  let allRels = sortBy (comparing (Down . VersionKey . prVersion)) (filter (notElem '-' . prVersion) (M.elems (piVersions idx)))
      compat = filter (\r -> meetsMinFpr version (prMinFpr r)) allRels
   in case compat of
        (r : _) -> pure r
        [] -> case allRels of
          [] | pre <- M.keys (piVersions idx), not (null pre) ->
                 die ("package `" ++ piName idx ++ "` has only prereleases: add one by name (" ++ piName idx ++ "@" ++ last pre ++ ")")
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
cmdInstall version args0 = do
  let (regFlag, args) = parseRegistryFlag args0
  unless (null args) $ die "usage: fpr pkg install"
  root <- findProjectRoot
  let lockPath = root </> lockFileName
  hasLock <- doesFileExist lockPath
  unless hasLock $ die ("no " ++ lockFileName ++ " found in " ++ root)
  lock <- readLockFile lockPath
  case [lp | lp <- M.elems lock, not (meetsMinFpr version (lpMinFpr lp))] of
    [] -> pure ()
    (lp : _) -> die (lpName lp ++ " " ++ lpVersion lp ++ " requires fpr >= " ++ fromMaybe "" (lpMinFpr lp) ++ " (running fpr " ++ version ++ ")")
  forM_ (M.elems lock) $ \lp -> do
    materializePkg regFlag root lp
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
      state <- installedState root lp
      putStrLn
        ( lpName lp
            ++ "  "
            ++ lpVersion lp
            ++ "  sha256:"
            ++ take 12 (lpSha256 lp)
            ++ "  entry="
            ++ lpEntry lp
            ++ "  ["
            ++ state
            ++ "]"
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
  commitLock Nothing root lock lock'
  forM_ (M.keys (M.difference (M.delete name lock) lock')) $ \n -> putStrLn ("removed " ++ n ++ " (no longer needed)")
  putStrLn ("removed " ++ name)

-- What is installed, against the archive the lock names.
installedState :: FilePath -> LockedPkg -> IO String
installedState root lp = do
  let dir = depDir root (lpName lp)
  there <- doesDirectoryExist dir
  if not there then pure "missing - run `fpr pkg install`" else do
    cache <- pkgCacheDir
    let tarPath = cache </> (lpSha256 lp ++ ".tar.gz")
    have <- doesFileExist tarPath
    good <- if have then (== Right (lpSha256 lp)) <$> sha256File tarPath else pure False
    if not good then pure "installed, not verified" else do
      want <- either (const []) id <$> readArchive tarPath
      disk <- treeFiles dir
      same <- fmap and . forM want $ \(p, bytes) -> if p `elem` disk then (== bytes) <$> B.readFile (dir </> p) else pure False
      marker <- if ".fpr-entry" `elem` disk then trim . B8.unpack <$> B.readFile (dir </> ".fpr-entry") else pure ""
      pure (if same && marker == lpEntry lp && sort disk == sort (".fpr-entry" : map fst want) then "installed" else "modified - run `fpr pkg install`")

-- Every file below a directory, relative; a link is listed and not followed.
treeFiles :: FilePath -> IO [FilePath]
treeFiles top = go ""
  where
    go rel = do
      names <- sort <$> listDirectory (top </> rel)
      fmap concat . forM names $ \n -> do
        let p = if null rel then n else rel ++ "/" ++ n
        link <- pathIsSymbolicLink (top </> p)
        isDir <- doesDirectoryExist (top </> p)
        if isDir && not link then go p else pure [p]

-- ---- pack --------------------------------------------------------------------

data PackArgs = PackArgs
  { paMinFpr :: Maybe String,
    paDescription :: Maybe String,
    paIncludes :: [String],
    paOut :: Maybe String,
    paRest :: [String]
  }

cmdPack :: String -> [String] -> IO ()
cmdPack version args0 = do
  let pa = parsePack args0
      usage = "usage: fpr pkg pack NAME VERSION ENTRY [--min-fpr=VER] [--description=TEXT] [--include=PATH]... [--out=DIR]"
  (pkgName, pkgVer, entry0) <- case paRest pa of
    [n, v, e] | not (any ("-" `isPrefixOf`) [n, v, e]) -> pure (n, v, e)
    _ -> die usage
  either die pure (checkName pkgName >> checkVersion pkgVer)
  entry <- either die pure (insidePath entry0)
  includes <- mapM (either die pure . insidePath) (paIncludes pa)
  unless (takeExtension entry `elem` [".fpr", ".sol"]) $ die ("entry `" ++ entry ++ "` must be a .fpr or .sol file")
  entryExists <- doesFileExist entry
  unless entryExists $ die ("entry file `" ++ entry ++ "` does not exist in current directory")
  files <- packFiles includes
  unless (entry `elem` files) $ die ("entry file `" ++ entry ++ "` is not packed (is it in a hidden, build or dist directory?)")
  -- its dependencies are what this project added by name, at those versions
  lock <- readLockFile lockFileName
  let minFpr = fromMaybe (takeWhile (/= '-') version) (paMinFpr pa)
      tarName = pkgName ++ "-" ++ pkgVer ++ ".tar.gz"
      deps = [(lpName p, JStr (lpVersion p)) | p <- M.elems lock, lpDirect p]
  outDir <- maybe getCurrentDirectory (\d -> createDirectoryIfMissing True d >> canonicalizePath d) (paOut pa)
  bytes <- forM files $ \f -> (,) f <$> B.readFile f
  tmp <- freshDir outDir "pack"
  let part = tmp </> "archive"
      stop msg = removePathForcibly tmp >> die msg
  gzipTo part (writeTar bytes) >>= either stop pure
  -- what `add` would refuse is not published
  readArchive part >>= either (\e -> stop ("cannot pack: " ++ e)) (const (pure ()))
  sha <- sha256File part >>= either stop pure
  let release = JObj [("url", JStr tarName), ("sha256", JStr sha), ("entry", JStr entry), ("min_fpr", JStr minFpr), ("deps", JObj deps)]
      idxPath = outDir </> "index" </> (pkgName ++ ".json")
  hasIdx <- doesFileExist idxPath
  old <- if hasIdx && isJust (paOut pa) then readFile idxPath >>= either (\e -> stop (idxPath ++ ": " ++ e)) pure . withIndex pkgName else pure []
  let versions = case lookup "versions" old of Just (JObj vs) -> vs; _ -> []
  -- a published version never changes
  case lookup pkgVer versions >>= jLookup "sha256" of
    Just (JStr h) | h /= sha -> stop (pkgName ++ " " ++ pkgVer ++ " is already in " ++ idxPath ++ " with other contents; publish a new version")
    _ -> pure ()
  let description = fromMaybe (case lookup "description" old of Just (JStr d) -> d; _ -> "") (paDescription pa)
      keep = [kv | kv@(k, _) <- old, k `notElem` ["schema", "name", "description", "versions"]]
      idx = JObj ([("schema", JNum (show supportedIndexSchema)), ("name", JStr pkgName), ("description", JStr description)] ++ keep
              ++ [("versions", JObj (filter ((/= pkgVer) . fst) versions ++ [(pkgVer, release)]))])
  renameFile part (outDir </> tarName)
  removePathForcibly tmp
  forM_ files $ \f -> putStrLn ("  " ++ f)
  putStrLn ("packed " ++ (outDir </> tarName) ++ "  (" ++ show (length files) ++ " files)")
  putStrLn ("sha256 " ++ sha)
  case paOut pa of
    Just _ -> do
      createDirectoryIfMissing True (takeDirectory idxPath)
      writeFile (idxPath ++ ".tmp") (renderJson idx ++ "\n")
      renameFile (idxPath ++ ".tmp") idxPath
      putStrLn ("wrote  " ++ idxPath)
    Nothing -> putStrLn "" >> putStrLn (renderJson idx)
  where
    withIndex name text = do
      v <- parseJson text
      _ <- parseIndex name text
      case v of
        JObj kvs -> Right kvs
        _ -> Left "not an object"
    parsePack = foldl step (PackArgs Nothing Nothing [] Nothing [])
    step pa a
      | Just v <- flag "--min-fpr=" = pa {paMinFpr = Just v}
      | Just v <- flag "--description=" = pa {paDescription = Just v}
      | Just v <- flag "--include=" = pa {paIncludes = paIncludes pa ++ [v]}
      | Just v <- flag "--out=" = pa {paOut = Just v}
      | otherwise = pa {paRest = paRest pa ++ [a]}
      where
        flag f = if f `isPrefixOf` a then Just (drop (length f) a) else Nothing

-- The sources of the current directory: named by what a package is for, so that a
-- credential or a build product beside them is not published.  Hidden names, and
-- `build` and `dist` at the top, are never looked into; --include adds a path.
packFiles :: [FilePath] -> IO [FilePath]
packFiles includes = do
  found <- go ""
  extra <- fmap concat . forM includes $ \p -> do
    isDir <- doesDirectoryExist p
    isFile <- doesFileExist p
    if isDir then map ((p ++ "/") ++) <$> treeFiles p else if isFile then pure [p] else die ("--include=" ++ p ++ ": no such file")
  let files = S.toAscList (S.fromList (found ++ extra))
  forM_ files $ \f -> do
    either die pure (() <$ insidePath f)
    linked <- or <$> mapM pathIsSymbolicLink (parents f)
    when linked $ die ("cannot pack: `" ++ f ++ "` is a symbolic link or in one: a package holds plain files only")
  pure files
  where
    go rel = do
      names <- sort <$> listDirectory (if null rel then "." else rel)
      fmap concat . forM names $ \n -> do
        let p = if null rel then n else rel ++ "/" ++ n
            hidden = "." `isPrefixOf` n || (null rel && n `elem` ["build", "dist"])
        isDir <- doesDirectoryExist p
        link <- pathIsSymbolicLink p
        if hidden then pure [] else
          if isDir && link then die ("cannot pack: `" ++ p ++ "` is a symbolic link to a directory") else
          if isDir then go p else pure [p | source n]
    source n = takeExtension n `elem` [".fpr", ".sol"] || any (`isPrefixOf` n) ["README", "LICENSE", "LICENCE", "NOTICE", "COPYING", "CHANGELOG"]
    parents f = [intercalate "/" (take k ps) | let ps = splitOn '/' f, k <- [1 .. length ps]]

-- The same files give the same bytes: sorted, with no times, owners or modes.
writeTar :: [(FilePath, B.ByteString)] -> B.ByteString
writeTar files = B.concat (concatMap entry files ++ [B.replicate 1024 0])
  where
    entry (p, bytes) =
      let name = TE.encodeUtf8 (T.pack p)
          plain = B.length name <= 100 && B.all (< 128) name
          record = paxRecord (B8.append (B8.pack "path=") name)
       in (if plain then [] else [header 'x' (B8.pack "pax") (B.length record), padded record])
            ++ [header '0' (if plain then name else B8.pack "file") (B.length bytes), padded bytes]
    padded b = B.append b (B.replicate ((-(B.length b)) `mod` 512) 0)
    paxRecord kv = let n = fixed (B.length kv + 2) in B.concat [B8.pack (show n), B8.pack " ", kv, B8.pack "\n"]
      where fixed base = let go n = let m = base + length (show n) in if m == n then n else go m in go base
    header t name size =
      let f n b = B.append b (B.replicate (n - B.length b) 0)
          oct n v = B8.pack (let d = showOct v "" in replicate (n - 1 - length d) '0' ++ d ++ "\0")
          build ck = B.concat [f 100 name, oct 8 (0o644 :: Int), oct 8 0, oct 8 0, oct 12 size, oct 12 0, ck, B8.pack [t], f 100 B.empty, B8.pack "ustar\0", B8.pack "00", B.replicate 247 0]
          total = sum (map fromIntegral (B.unpack (build (B8.replicate 8 ' ')))) :: Int
       in build (B8.pack (let d = showOct total "" in replicate (6 - length d) '0' ++ d ++ "\0 "))

-- Through `gzip -n`: no name or time in the header.
gzipTo :: FilePath -> B.ByteString -> IO (Either String ())
gzipTo path bytes = do
  r <- try $ withBinaryFile path WriteMode $ \h ->
    withCreateProcess (proc "gzip" ["-n", "-9", "-c"]) {std_in = CreatePipe, std_out = UseHandle h} $ \mi _ _ ph -> case mi of
      Just i -> hSetBinaryMode i True >> B.hPut i bytes >> hClose i >> waitForProcess ph
      Nothing -> ioError (userError "no pipe")
  pure $ case r of
    Right ExitSuccess -> Right ()
    Right _ -> Left "gzip failed"
    Left e -> Left ("failed to run gzip: " ++ show (e :: SomeException))

-- ---- Small utilities -------------------------------------------------------

trim :: String -> String
trim = f . f where f = reverse . dropWhile isSpace
