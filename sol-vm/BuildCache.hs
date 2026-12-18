-- The compiler owns lookup keys. Immutable blobs share storage across those
-- keys without assuming two different compiler configurations are equivalent.
module BuildCache (command, withCache, intern, touch, report) where

import Blake3 (blake3Hex)
import Control.Exception (bracket)
import Control.Monad (foldM, forM, forM_, unless, when)
import qualified Data.ByteString as B
import Data.Char (isHexDigit)
import Data.List (isPrefixOf, sortOn, partition, isInfixOf, stripPrefix)
import qualified Data.List.NonEmpty as NE
import qualified Data.Map.Strict as M
import Data.Time.Clock
import System.Directory
import System.Environment (lookupEnv)
import System.Exit (die)
import System.FilePath
import System.IO (SeekMode (AbsoluteSeek), hPutStrLn, stderr)
import System.IO.Error
import qualified System.Posix.Files as F
import System.Posix.IO
import System.Posix.Process (getProcessID)
import Text.Read (readMaybe)

root :: IO FilePath
root = getXdgDirectory XdgCache "fpr"

-- Readers span compilation, assembly and linking. An exec releases the lock.
locked :: FilePath -> LockRequest -> IO a -> IO a
locked dir mode action = do
  createDirectoryIfMissing True dir
  linked <- pathIsSymbolicLink dir
  when linked (die "refusing linked cache root")
  bracket (openFd (dir </> "cache.lock") ReadWrite defaultFileFlags {creat = Just 0o600}) closeFd $ \fd -> do
    setFdOption fd CloseOnExec True
    waitToSetLock fd (mode, AbsoluteSeek, 0, 0)
    action

withCache :: IO a -> IO a
withCache action = do
  dir <- root
  configured <- lookupEnv "FPR_CACHE_MAX_MIB"
  forM_ configured $ \raw -> do
    budget <- limit raw
    let marker = dir </> "last-gc"
    now <- getCurrentTime
    due <- catchIOError ((> 3600) . diffUTCTime now <$> getModificationTime marker)
      (\e -> if isDoesNotExistError e then pure True else ioError e)
    when due $ catchIOError (locked dir WriteLock $ do
      collect dir False False budget
      pid <- getProcessID
      let tmp = marker ++ ".tmp-" ++ show pid
      writeFile tmp ""
      renameFile tmp marker) (hPutStrLn stderr . ("cache maintenance: " ++) . show)
  locked dir ReadLock action

touch :: FilePath -> IO ()
touch path = do
  now <- getCurrentTime
  setAccessTime path now

digest :: FilePath -> IO String
digest path = blake3Hex 32 <$> B.readFile path

-- Link creation is atomic. A second publisher can win the race. Never
-- rewrite a linked inode in place, including when repairing corruption.
--
-- Parallel builds publish the same object by renaming their own copy over
-- `path`, and `relink` does the same. On Linux, link(2) fails with ENOENT when
-- such a rename replaces `path` between the name lookup and the link, although
-- the name never stops existing. Then start again from the file now there.
-- Each retry needs another writer to have replaced `path`, so the retries end
-- when the writers do; if `path` is really gone, the stat below reports it.
intern :: FilePath -> FilePath -> IO String
intern dir path = do
  st <- F.getSymbolicLinkStatus path
  unless (F.isRegularFile st) $ die ("invalid cache file " ++ path)
  key <- digest path
  let pool = dir </> "blobs"
      blob = pool </> key
  createDirectoryIfMissing True pool
  linked <- pathIsSymbolicLink pool
  when linked (die "refusing linked blob directory")
  linkedNow <- tryIOError (F.createLink path blob)
  case linkedNow of
    Right () -> pure key
    Left e
      | isDoesNotExistError e -> intern dir path
      | isAlreadyExistsError e -> do
          old <- F.getSymbolicLinkStatus blob
          unless (F.isRegularFile old) (die ("invalid blob " ++ blob))
          unless (identity old == identity st) $ do
            expected <- digest blob
            unless (expected == key) (die ("corrupt blob " ++ blob))
            relink blob path
          pure key
      | otherwise -> ioError e

relink :: FilePath -> FilePath -> IO ()
relink blob path = do
  pid <- getProcessID
  let tmp = path ++ ".link-" ++ show pid
  F.createLink blob tmp
  renameFile tmp path
  -- POSIX rename is a no-op if another writer already installed it.
  catchIOError (removeFile tmp) (\err -> unless (isDoesNotExistError err) (ioError err))

-- The retired frames harness left hash/emit executables in older trees.
-- Keep them local and executable. Never mix them into the data blob pool.
compactHelpers :: IO ()
compactHelpers = do
  let base = "build/test-helpers/frames"
  paths <- foldM (\parents component -> do
    candidates <- concat <$> mapM children parents
    pure [d | d <- candidates, takeFileName d == component]) ["."] (splitDirectories base)
  dirs <- concat <$> mapM children paths
  emitters <- concat <$> mapM children (filter (hex 64 . takeFileName) dirs)
  _ <- foldM share M.empty [p | p <- emitters, takeFileName p == "emit"]
  pure ()
  where
    share seen p = do
      st <- F.getSymbolicLinkStatus p
      if not (F.isRegularFile st) || F.linkCount st /= 1 then pure seen else do
        key <- digest p
        let k = (key,F.fileMode st)
        case M.lookup k seen of
          Nothing -> pure (M.insert k p seen)
          Just original -> relink original p >> pure seen

identity :: F.FileStatus -> (Integer, Integer)
identity s = (fromIntegral (F.deviceID s), fromIntegral (F.fileID s))

data Entry = Entry String FilePath F.FileStatus
pathOf (Entry _ p _) = p
kind (Entry k _ _) = k
status (Entry _ _ s) = s
size = fromIntegral . F.fileSize . status :: Entry -> Integer

-- Only known generated filenames, at fixed depths. Never descend through
-- symlinks or inspect package archives, manifests or project directories.
children :: FilePath -> IO [FilePath]
children d = do
  exists <- doesDirectoryExist d
  if not exists then pure [] else do
    linked <- pathIsSymbolicLink d
    if linked then pure [] else map (d </>) <$> listDirectory d

hex n s = length s == n && all isHexDigit s
unit f = or [hex 12 (take 12 rest) && "-ccore" `isInfixOf` rest |
             prefix <- ["prelude-", "u-"], Just rest <- [stripPrefix prefix f]]

scan :: FilePath -> IO [Entry]
scan dir = do
  let files label d accept = do
        paths <- children d
        fmap concat $ forM (filter (accept . takeFileName) paths) $ \p -> do
          s <- F.getSymbolicLinkStatus p
          pure [Entry label p s | F.isRegularFile s]
      runName f = let (suffix, rest) = break (== '-') (reverse f)
                   in not (null rest) && not (null suffix) && length suffix <= 16 && all isHexDigit suffix
  builds <- children (dir </> "build")
  asm <- if dir </> "build" </> "units" `elem` builds
    then files "assembly" (dir </> "build" </> "units") (\f -> unit f && takeExtension f == ".s")
    else pure []
  dirs <- children (dir </> "unit-obj")
  objs <- forM dirs $ \d -> files "object" d (\f -> takeExtension f == ".o" && (unit f || hex 64 (dropExtension f)))
  runs <- files "run" (dir </> "run") runName
  blobs <- files "blob" (dir </> "blobs") (hex 64)
  pure (asm ++ concat objs ++ runs ++ blobs)

groups :: [Entry] -> [NE.NonEmpty Entry]
groups = M.elems . M.fromListWith (<>) . map (\e -> (identity (status e), NE.singleton e))

report :: IO ()
report = do
  dir <- root
  present <- doesDirectoryExist dir
  unless present $ putStrLn "managed cache empty"
  when present $ locked dir ReadLock $ do
    entries <- scan dir
    putStrLn ("managed cache " ++ dir)
    forM_ ["assembly","object","run","blob"] $ \k -> do
      let es = filter ((==k) . kind) entries
      putStrLn (k ++ " " ++ show (length es) ++ " paths, " ++ show (sum (map size es)) ++ " logical bytes")
    let total = sum (map (size . NE.head) (groups entries))
    let aliases = sum [size e | e <- entries, kind e /= "blob"]
    putStrLn ("unique inode bytes " ++ show total)
    putStrLn ("deduplicated bytes " ++ show (max 0 (aliases - total)))

collect :: FilePath -> Bool -> Bool -> Integer -> IO ()
collect dir verbose dry budget = do
  entries <- scan dir
  let ranked = sortOn (maximum . fmap (F.accessTimeHiRes . status)) (groups entries)
      used = sum (map (size . NE.head) ranked)
      eligible es = fromIntegral (F.linkCount (status (NE.head es))) == length es
      (orphans, live) = partition (all ((=="blob") . kind)) (filter eligible ranked)
      choose n (es:rest) | n > budget = es : choose (n - size (NE.head es)) rest
      choose _ _ = []
      plan = orphans ++ choose (used - sum (map (size . NE.head) orphans)) live
  when verbose $ putStrLn ((if dry then "would remove " else "removing ") ++ show (length (concatMap NE.toList plan))
    ++ " paths, " ++ show (sum (map (size . NE.head) plan)) ++ " unique bytes")
  unless dry $ mapM_ (removeFile . pathOf) (concatMap NE.toList plan)

limit :: String -> IO Integer
limit s = case readMaybe s of
  Just n | n >= 0 -> pure (n * 1048576)
  _ -> die "expected a nonnegative MiB limit"

command :: [String] -> IO ()
command args = do
  dir <- root
  case args of
    ["stats"] -> report
    ["doctor"] -> locked dir WriteLock $ do
      entries <- scan dir
      forM_ (filter ((=="blob") . kind) entries) $ \e -> do
        key <- digest (pathOf e)
        unless (key == takeFileName (pathOf e)) (die ("corrupt blob " ++ pathOf e))
      putStrLn "cache blobs verified"
    ["compact","--test-helpers"] -> locked dir WriteLock compactHelpers
    ["compact"] -> locked dir WriteLock $ do
      entries <- scan dir
      forM_ entries $ \e -> when (kind e `elem` ["assembly","object"] && F.linkCount (status e) == 1) $ do
        _ <- intern dir (pathOf e)
        pure ()
    "gc":flags | all (\f -> f == "--dry-run" || "--max-mib=" `isPrefixOf` f) flags -> do
      raw <- case [drop 10 f | f <- flags, "--max-mib=" `isPrefixOf` f] of
        [] -> maybe "8192" id <$> lookupEnv "FPR_CACHE_MAX_MIB"
        [s] -> pure s
        _ -> die "duplicate size limit"
      budget <- limit raw
      locked dir WriteLock (collect dir True ("--dry-run" `elem` flags) budget)
    _ -> die "usage: fpr cache stats|doctor|compact [--test-helpers]|gc [--dry-run] [--max-mib=N]"
