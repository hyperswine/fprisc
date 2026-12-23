{-# OPTIONS_GHC -O2 #-}
-- Cache checksums and serialization are hot on every invocation, even when
-- the rest of the development compiler is built without optimization.
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DeriveAnyClass #-}

-- A disposable compiler-result cache, never a cache of evaluated values or
-- effects. Imports are resolved before lookup. Exact encoded inputs are checked
-- after the filename hash, so hash collisions cannot select a different program.
module Sol.Cache
  ( Prepared (..),
    ImportStamp,
    cacheDirectory,
    cached,
    cachedModule,
    cachedPrelude,
    checkedLibraries,
    recordCheckedLibraries,
    sourceDigest,
  phase, phaseIO
) where
import System.IO (hPutStrLn, stderr)

import Control.DeepSeq (NFData, force)
import Control.Exception (IOException, bracketOnError, catch, evaluate)
import Control.Monad (when)
import Data.Binary (Binary, decodeOrFail, encode)
import Data.Bits (xor)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import qualified Data.Map.Strict as M
import Data.Word (Word64)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Sol.Digest as Digest
import GHC.Generics (Generic)
import Numeric (showHex)
import System.Directory (createDirectoryIfMissing, getHomeDirectory, makeAbsolute, removeFile, renameFile)
import GHC.Clock (getMonotonicTimeNSec)
import Text.Printf (printf)
import System.Environment (getExecutablePath, lookupEnv)
import System.FilePath ((</>), takeDirectory)
import System.Info (arch, os, compilerName, compilerVersion)
import System.IO (hClose, openBinaryTempFile)
import System.Posix.Files (deviceID, fileID, fileSize, getFileStatus, modificationTimeHiRes, statusChangeTimeHiRes)
import Sol.JitCore (BinderSigs)
import Sol.Bytecode (BProg)
import Sol.Diagnostic (diagnostic)
import Sol.Lang (ConstructorDisplay, Name, Prog, STop)

data Prepared = Prepared
  { preparedCons :: M.Map Name (Int, Int, Int),
    preparedShapes :: M.Map [Name] Int,
    preparedCore :: Prog,
    preparedCode :: BProg,
    preparedRuns :: [Name],
    preparedSigs :: BinderSigs,
    preparedNotes :: [String],
    preparedDisplay :: ConstructorDisplay
  } deriving (Generic, NFData, Binary)

-- (qualified alias prefix, resolved module path, AST+content stamp, trusted)
type ImportStamp = (String, FilePath, BS.ByteString, Bool)

-- Changing the artifact format/meaning requires a new schema, even though a
-- rebuilt executable normally also invalidates all entries through its identity.
schema :: Int
schema = 13 -- Prepared retains declared constructor float widths

fingerprint :: BS.ByteString -> Word64
fingerprint = BS.foldl' (\h b -> (h `xor` fromIntegral b) * 0x100000001b3) 0xcbf29ce484222325

-- FNV selects filenames only. Compact content identities use SHA-256;
-- the complete structured key is still compared after loading each entry.
sourceDigest :: String -> IO BS.ByteString
sourceDigest = Digest.hash . TE.encodeUtf8 . T.pack

traceCache :: String -> IO ()
traceCache msg = do
  enabled <- (== Just "1") <$> lookupEnv "SOL_CACHE_TRACE"
  when enabled (diagnostic ("[sol cache] " ++ msg))

ignoreIO :: IO () -> IO ()
ignoreIO action = action `catch` (\(_ :: IOException) -> pure ())

cacheIdentity :: IO (Int, String, (String, String, String, String))
cacheIdentity = do
  exe <- getExecutablePath >>= makeAbsolute
  st <- getFileStatus exe
  let statId = show (exe, deviceID st, fileID st, fileSize st, modificationTimeHiRes st, statusChangeTimeHiRes st)
  pure (schema, statId, (arch, os, compilerName, show compilerVersion))

cacheSlot :: Binary a => Maybe FilePath -> a -> IO (FilePath, BS.ByteString)
cacheSlot msubdir payload = do
  ident <- cacheIdentity
  dir <- cacheDirectory
  let key = BL.toStrict (encode (ident, payload))
      name = showHex (fingerprint key) "" ++ ".cache"
      file = maybe (dir </> name) (\sub -> dir </> sub </> name) msubdir
  _ <- evaluate (BS.length key)
  pure (file, key)

-- Stat identity avoids reading/hash-scanning the entire executable on every
-- tiny invocation. Replacement/rebuild changes inode, size, mtime or ctime;
-- compiler/runtime ABI and schema are also part of the exact input key.
cached :: FilePath -> String -> String -> [ImportStamp] -> IO Prepared -> IO Prepared
cached path src prelude importStamps compile = do
  flag <- lookupEnv "SOL_CACHE"
  inspect <- mapM lookupEnv ["SOL_TYPES", "SOL_WIDTHS"]
  if flag == Just "0" || Just "1" `elem` inspect
    then traceCache "disabled" >> compile
    else do
      context <- phaseIO "cache-key" (Just <$> cacheContext) `catch` (\(_ :: IOException) -> pure Nothing)
      case context of
        Nothing -> traceCache "unavailable" >> compile
        Just (file, key) -> do
          hit <- phase "cache-read" (readEntry file key)
          case hit of
            Just prepared -> do
              traceCache "hit"
              mapM_ diagnostic (preparedNotes prepared)
              pure prepared
            Nothing -> do
              traceCache "miss"
              prepared <- compile
              phase "cache-write" (writeEntry file key prepared)
              pure prepared
  where
    cacheContext = do
      preludeStamp <- sourceDigest prelude
      absolute <- makeAbsolute path
      options <- mapM lookupEnv ["SOL_NOTYPES", "SOL_NO_SAFETY", "FPR_HOME", "FPR_PATH", "FPR_ALIASES", "FPR_NO_SPEC", "SOL_TYPED_CORE"]
      cacheSlot Nothing (absolute, path, src, preludeStamp, importStamps, options)

-- Entries are private local build products. This checksum detects accidental
-- corruption, not deliberate rewriting by an attacker who owns the cache.
magic :: BS.ByteString
magic = BS.pack [70,80,82,83,79,76,49,10]

maxEntryBytes :: Int
maxEntryBytes = 64 * 1024 * 1024

readEntry :: (Binary a, NFData a) => FilePath -> BS.ByteString -> IO (Maybe a)
readEntry file key = readIt `catch` (\(_ :: IOException) -> pure Nothing)
  where
    readIt = do
      st <- getFileStatus file
      if fileSize st > fromIntegral maxEntryBytes then pure Nothing else do
        bytes <- phaseIO "cache-file-read" (BS.readFile file >>= evaluate)
        let (header, rest) = BS.splitAt 8 bytes
            (sumBytes, payload) = BS.splitAt 8 rest
        if header /= magic || BS.length sumBytes /= 8 || BS.length bytes > maxEntryBytes
          then pure Nothing
          else case decodeOrFail (BL.fromStrict sumBytes) of
            Right (_, _, checksum) -> do
              ok <- phaseIO "cache-checksum" (evaluate (checksum == fingerprint payload))
              if not ok then pure Nothing else do
                decoded <- phaseIO "cache-decode" (evaluate (decodeOrFail (BL.fromStrict payload)))
                case decoded of
                  Right (remaining, _, (savedKey, prepared))
                    | BL.null remaining && savedKey == key -> Just <$> phaseIO "cache-force" (evaluate (force prepared))
                  _ -> pure Nothing
            _ -> pure Nothing

writeEntry :: Binary a => FilePath -> BS.ByteString -> a -> IO ()
writeEntry file key prepared = writeIt `catch` (\(_ :: IOException) -> traceCache "write unavailable")
  where
    writeIt = do
      let payload = BL.toStrict (encode (key, prepared))
          bytes = magic <> BL.toStrict (encode (fingerprint payload)) <> payload
      if BS.length bytes > maxEntryBytes then traceCache "entry too large" else do
        let dir = takeDirectory file
        createDirectoryIfMissing True dir
        bracketOnError (openBinaryTempFile dir ".sol-cache-")
          (\(tmp, h) -> ignoreIO (hClose h) >> ignoreIO (removeFile tmp))
          (\(tmp, h) -> BS.hPut h bytes >> hClose h >> renameFile tmp file)

-- Parsed module artifacts also save the position-independent pin hash. Always
-- read the source first: neither timestamps nor a filename hash establish trust.
cacheDirectory :: IO FilePath
cacheDirectory = do
  explicit <- lookupEnv "SOL_CACHE_DIR"
  xdg <- lookupEnv "XDG_CACHE_HOME"
  case explicit of
    Just path -> pure path
    Nothing -> maybe ((</> ".sol/cache") <$> getHomeDirectory) (pure . (</> "sol")) xdg

cachedModule :: FilePath -> String -> IO (Either String (String, [STop])) -> IO (Either String (String, [STop]))
cachedModule = cachedParse "modules"

-- The parsed prelude (Sol.Main.preludeTops), in its own directory: same key
-- discipline as a module (schema + executable identity + source), so a new
-- build or a new prelude text can never read an old parse.
cachedPrelude :: String -> IO (Either String (String, [STop])) -> IO (Either String (String, [STop]))
cachedPrelude = cachedParse "prelude" "<sol-prelude>"

cachedParse :: FilePath -> FilePath -> String -> IO (Either String (String, [STop])) -> IO (Either String (String, [STop]))
cachedParse subdir path src parseIt = do
  disabled <- (== Just "0") <$> lookupEnv "SOL_CACHE"
  if disabled then parseIt else do
    context <- (Just <$> moduleContext) `catch` (\(_ :: IOException) -> pure Nothing)
    case context of
      Nothing -> parseIt
      Just (file, key) -> do
        hit <- readEntry file key
        case hit of
          Just value -> pure (Right value)
          Nothing -> do
            result <- parseIt
            case result of
              Right value -> writeEntry file key value
              Left _ -> pure ()
            pure result
  where
    moduleContext = do
      sourceKey <- if subdir == "prelude" then sourceDigest src else pure (TE.encodeUtf8 (T.pack src))
      absolute <- makeAbsolute path
      cacheSlot (Just subdir) (absolute, path, sourceKey)

-- ---- checked-library verdicts (docs/2026-10-29-SOL-LIBRARY-CHECK-CACHE.md) --
-- A verdict records whether this exact set of spliced `use` libraries (their
-- renamed top-level declarations, which include their own dependencies)
-- passes the whole pipeline ON ITS OWN, with no user program, under this
-- executable and these options, together with the libraries' ordered record
-- shape declarations so sliced compiles need not re-expand all library structs.
libraryKey :: String -> [String] -> IO (Maybe (FilePath, BS.ByteString))
libraryKey digest options = (Just <$> cacheSlot (Just "libchecks") (options, digest)) `catch` (\(_ :: IOException) -> pure Nothing)

-- Nothing: no verdict yet. Just (True, shapes): the libraries compile on their
-- own with those record shapes. Just (False, []): they do not (they need
-- declarations from the program that uses them).
checkedLibraries :: String -> [String] -> IO (Maybe (Bool, [STop]))
checkedLibraries digest options = do
  disabled <- (== Just "0") <$> lookupEnv "SOL_CACHE"
  if disabled then pure Nothing else do
    k <- libraryKey digest options
    case k of
      Nothing -> pure Nothing
      Just (file, key) -> readEntry file key

recordCheckedLibraries :: String -> [String] -> (Bool, [STop]) -> IO ()
recordCheckedLibraries digest options verdict = do
  disabled <- (== Just "0") <$> lookupEnv "SOL_CACHE"
  if disabled then pure () else do
    k <- libraryKey digest options
    mapM_ (\(file, key) -> writeEntry file key verdict) k

-- Optional phase wall times (formerly Sol.Cache)
phase :: NFData a => String -> IO a -> IO a
phase name action = do
  enabled <- (== Just "1") <$> lookupEnv "SOL_TIMINGS"
  if not enabled then action else do
    start <- getMonotonicTimeNSec
    result <- action >>= evaluate . force
    end <- getMonotonicTimeNSec
    hPutStrLn stderr (printf "[sol timing] %s: %.3f ms" name (fromIntegral (end - start) / 1e6 :: Double))
    pure result

-- For completed I/O operations such as commit, whose work is performed before
-- returning. Unlike phase this does not force a pure result's internal fields.
phaseIO :: String -> IO a -> IO a
phaseIO name action = do
  enabled <- (== Just "1") <$> lookupEnv "SOL_TIMINGS"
  if not enabled then action else do
    start <- getMonotonicTimeNSec
    result <- action
    end <- getMonotonicTimeNSec
    hPutStrLn stderr (printf "[sol timing] %s: %.3f ms" name (fromIntegral (end - start) / 1e6 :: Double))
    pure result
