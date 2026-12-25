-- Host module publication is separate from source versioning: readers never
-- learn about an image until its build and atomic install have completed.
module Publish (publishMain, watchMain) where

import Blake3 (moduleHashDigits, readModuleHash, showModuleHash, storeBlobName)
import Control.Concurrent (threadDelay, myThreadId, throwTo)
import Control.Exception (IOException, AsyncException(UserInterrupt), bracket, catch)
import Control.Monad (forM, unless, when)
import Codegen (codegenRev)
import Data.Char (isAlphaNum, isSpace)
import Data.IORef (newIORef)
import qualified Data.Map.Strict as M
import Modules (loadModule, muHash)
import qualified Data.ByteString as B
import Data.List (intercalate, isPrefixOf, isSuffixOf)
import System.Directory
import System.Environment (getExecutablePath, getEnvironment)
import System.Exit
import System.FilePath
import System.Info (os, arch)
import System.IO
import System.Process (rawSystem, proc, createProcess, CreateProcess(..), getProcessExitCode, waitForProcess, getPid, ProcessHandle)
import System.Posix.Signals (installHandler, Handler(Catch), sigTERM, signalProcessGroup)

data ModuleWatch = ModuleWatch
  { mwName :: String
  , mwSource :: Maybe FilePath
  } deriving (Eq, Show)

publishMain :: [String] -> IO ()
publishMain args = case args of
  ["--stored", name] -> do
    unless (validName name) $ failWith "publish: invalid module name"
    withPublisher $ do
      (version, hash) <- latestBinding name
      publishBinding name version hash
  [source] -> do
    let name = takeBaseName source
    unless (validName name) $ failWith "publish: invalid module name"
    withPublisher $ do
      exe <- getExecutablePath
      ec <- rawSystem exe ["commit", source]
      unless (ec == ExitSuccess) $ exitWith ec
      (version, hash) <- latestBinding name
      publishBinding name version hash
  _ -> failWith "usage: fpr publish <module.fpr> | --stored <name>"

watchMain :: [String] -> IO ()
watchMain args0 =
  let (watchArgs, tailArgs) = break (== "--") args0
      appArgs = case tailArgs of ("--" : xs) -> xs; _ -> []
   in case watchArgs of
        [source, "--once"] | null appArgs -> publishMain [source]
        [source] | null appArgs, not ("-" `isPrefixOf` source) -> watchSingleModule source
        source : rest | not ("-" `isPrefixOf` source) -> case parseAppFlags rest of
          Right (modSpecs, restart) | not (null modSpecs) -> do
            specs <- mapM (resolveModuleWatch (takeDirectory source)) modSpecs
            watchApp source specs restart appArgs
          Right _ -> failWith watchUsage
          Left err -> failWith ("watch: " ++ err ++ "\n" ++ watchUsage)
        _ -> case parseAppFlags watchArgs of
          Right (cliMods, cliRestart) -> watchProject cliMods cliRestart appArgs
          Left err -> failWith ("watch: " ++ err ++ "\n" ++ watchUsage)

watchSingleModule :: FilePath -> IO ()
watchSingleModule source = do
  exe <- getExecutablePath
  let loop previous = do
        current <- (Just <$> B.readFile source) `catch` unreadable
        when (current /= previous && current /= Nothing) $ do
          result <- rawSystem exe ["publish", source]
          unless (result == ExitSuccess) $
            hPutStrLn stderr "watch: publication refused; previous image remains current" >> hFlush stderr
        threadDelay 100000
        loop current
  loop Nothing
  where
    unreadable :: IOException -> IO (Maybe B.ByteString)
    unreadable e = hPutStrLn stderr ("watch: " ++ show e) >> pure Nothing

parseAppFlags :: [String] -> Either String ([String], Bool)
parseAppFlags = go [] False
  where
    go mods restart [] = Right (reverse mods, restart)
    go mods _ ("--restart-on-change" : rest) = go mods True rest
    go mods restart ("--module" : spec : rest) = go (spec : mods) restart rest
    go _ _ ["--module"] = Left "--module requires a module name or path"
    go _ _ (flag : _) = Left ("unknown option " ++ flag)

watchProject :: [String] -> Bool -> [String] -> IO ()
watchProject cliMods cliRestart appArgs = do
  found <- findManifest =<< getCurrentDirectory
  case found of
    Nothing -> failWith watchUsage
    Just root -> do
      setCurrentDirectory root
      text <- readFile (root </> "fpr.toml")
      case parseReloadManifest text of
        Left err -> failWith ("watch: " ++ err)
        Right (entry, tomlMods, tomlRestart) -> do
          let modSpecs = if null cliMods then tomlMods else cliMods
              restart = cliRestart || tomlRestart
          when (null modSpecs) $
            failWith "watch: fpr.toml has no [reload] modules = [...] and no --module flags were given"
          specs <- mapM (resolveModuleWatch (takeDirectory entry)) modSpecs
          watchApp entry specs restart appArgs

findManifest :: FilePath -> IO (Maybe FilePath)
findManifest dir = do
  has <- doesFileExist (dir </> "fpr.toml")
  if has then pure (Just dir)
  else do
    hasQos <- doesFileExist (dir </> "qos.toml")
    if hasQos || takeDirectory dir == dir then pure Nothing
    else findManifest (takeDirectory dir)

-- Minimal fpr.toml reader for `fpr watch`: extracts [project] entry and
-- [reload] modules / restart.
parseReloadManifest :: String -> Either String (FilePath, [String], Bool)
parseReloadManifest text = do
  kvs <- parseLines "" (lines text) []
  entry <- case lookup ("project", "entry") kvs of
    Just s -> Right (unquote s)
    Nothing -> Left "fpr.toml: [project] has no `entry`"
  mods <- case lookup ("reload", "modules") kvs of
    Nothing -> Right []
    Just raw -> parseStrList raw
  restart <- case lookup ("reload", "restart") kvs of
    Nothing -> Right False
    Just "true" -> Right True
    Just "false" -> Right False
    Just other -> Left ("fpr.toml: [reload] restart must be true or false (got " ++ other ++ ")")
  Right (entry, mods, restart)
  where
    parseLines _ [] acc = Right (reverse acc)
    parseLines sec (raw : rest) acc =
      let l = trim (stripComment raw)
       in if null l then parseLines sec rest acc
          else if "[" `isPrefixOf` l && "]" `isSuffixOf` l
            then parseLines (trim (init (drop 1 l))) rest acc
          else case break (== '=') l of
            (k, '=' : v) -> parseLines sec rest (((sec, trim k), trim v) : acc)
            _ -> parseLines sec rest acc
    unquote s
      | "\"" `isPrefixOf` s && "\"" `isSuffixOf` s && length s >= 2 = init (drop 1 s)
      | otherwise = s
    parseStrList raw
      | "[" `isPrefixOf` raw && "]" `isSuffixOf` raw =
          let inner = trim (init (drop 1 raw))
           in if null inner then Right [] else splitItems inner
      | otherwise = Left ("fpr.toml: [reload] modules must be a list of strings (got " ++ raw ++ ")")
    splitItems s = case s of
      '"' : rest -> case break (== '"') rest of
        (item, '"' : after) -> case trim after of
          "" -> Right [item]
          ',' : more -> (item :) <$> splitItems (trim more)
          _ -> Left "fpr.toml: [reload] modules items must be comma-separated"
        _ -> Left "fpr.toml: unterminated string in [reload] modules"
      _ -> Left "fpr.toml: [reload] modules items must be quoted strings"
    stripComment = scan False
      where
        scan _ [] = []
        scan q ('\\' : c : r) | q = '\\' : c : scan q r
        scan q ('"' : r) = '"' : scan (not q) r
        scan False ('#' : _) = []
        scan q (c : r) = c : scan q r
    trim = f . f where f = reverse . dropWhile isSpace

resolveModuleWatch :: FilePath -> String -> IO ModuleWatch
resolveModuleWatch appDir spec
  | '=' `elem` spec =
      let (name, _ : path) = break (== '=') spec
       in do
            unless (validName name) $ failWith ("watch: invalid module name `" ++ name ++ "` in --module " ++ spec)
            when (null path) $ failWith ("watch: missing file path in --module " ++ spec)
            unless (takeBaseName path == name) $
              failWith ("watch: --module " ++ spec ++ ": file basename `" ++ takeBaseName path ++ "` must match module name `" ++ name ++ "`")
            exists <- doesFileExist path
            unless exists $ failWith ("watch: module source not found: " ++ path)
            pure (ModuleWatch name (Just path))
  | ".fpr" `isSuffixOf` spec =
      let name = takeBaseName spec
       in do
            unless (validName name) $ failWith ("watch: invalid module name `" ++ name ++ "` from " ++ spec)
            exists <- doesFileExist spec
            unless exists $ failWith ("watch: module source not found: " ++ spec)
            pure (ModuleWatch name (Just spec))
  | otherwise = do
      unless (validName spec) $ failWith ("watch: invalid module name `" ++ spec ++ "`")
      let candidates =
            [ appDir </> (spec ++ ".fpr")
            , "src" </> (spec ++ ".fpr")
            , spec ++ ".fpr"
            ]
      found <- firstExisting candidates
      pure (ModuleWatch spec found)
  where
    firstExisting [] = pure Nothing
    firstExisting (p : ps) = do
      e <- doesFileExist p
      if e then pure (Just p) else firstExisting ps

-- Helpers

failWith :: String -> IO a
failWith s = hPutStrLn stderr s >> exitFailure

readExisting :: FilePath -> IO String
readExisting p = do
  present <- doesFileExist p
  if present then do s <- readFile p; length s `seq` pure s else pure ""

validName :: String -> Bool
validName name = not (null name) && all (\c -> isAlphaNum c || c `elem` "_-") name

withPublisher :: IO a -> IO a
withPublisher action = do
  createDirectoryIfMissing True ".fpr"
  bracket (createDirectory ".fpr/publication.lock" `catch` lockError)
          (const $ removeDirectory ".fpr/publication.lock") (const action)
  where
    lockError :: IOException -> IO ()
    lockError e = failWith ("publish: cannot acquire .fpr/publication.lock (another publisher or stale lock): " ++ show e)

latestBinding :: String -> IO (String, String)
latestBinding name = do
  db <- readExisting ".fpr/versions.db"
  case reverse [(v,h) | l <- lines db, [n,v,t] <- [words l], n == name, Just h <- [readModuleHash t]] of
    x : _ -> pure x
    [] -> failWith ("publish: no committed binding for " ++ name)

publishBinding :: String -> String -> String -> IO ()
publishBinding name version hash = do
  exe <- getExecutablePath
  unless (length hash == moduleHashDigits && all (`elem` "0123456789abcdef") hash) $ failWith "publish: invalid committed hash"
  cache <- newIORef M.empty
  frozen <- loadModule cache [] (".fpr/store" </> storeBlobName hash)
  case frozen of
    Right unit | muHash unit == hash -> pure ()
    _ -> failWith "publish: committed source identity mismatch"
  root <- makeAbsolute ".fpr/store"
  let target = os ++ "-" ++ arch ++ "-cg" ++ show codegenRev
      image = root </> (hash ++ "." ++ target ++ if os == "darwin" then ".dylib" else ".so")
      ledger = ".fpr/publications." ++ target ++ ".tsv"
  when (any (`elem` "\t\r\n") image) $ failWith "publish: store path contains a journal delimiter"
  history <- readExisting ledger
  let rows = [fields | line <- lines history, let fields = splitTabs line, length fields == 5]
      mine = [r | r@(n:_) <- rows, n == name]
      previous = case reverse mine of (_:_:_:h:_:[]) : _ -> h; _ -> ""
  unless (length rows == length (lines history) && all validRow rows) $ failWith "publish: malformed publication journal"
  exists <- doesFileExist image
  unless exists $ do
    -- Build the frozen blob, not the mutable scratch source. Temp image lives
    -- on the same filesystem; failed builds never touch the ledger.
    bracket (openTempFile root ".module-build")
            (\(p,h) -> hClose h `catch` ignore >> removeIfPresent p) $ \(tmp,h) -> do
      hClose h
      result <- rawSystem exe ["build", root </> storeBlobName hash, "--module", "-o", tmp]
      unless (result == ExitSuccess) $ exitWith result
      renameFile tmp image
  unless (previous == hash) $ atomicWrite ledger (history ++ intercalate "\t" [name,version,previous,hash,image] ++ "\n")
  -- The host-specific journal avoids mixing incompatible target artifacts.
  putStrLn ("published " ++ name ++ "." ++ version ++ "#" ++ showModuleHash hash ++ " " ++ image ++ " journal=" ++ ledger)
  hFlush stdout
  where
    ignore :: IOException -> IO ()
    ignore _ = pure ()

removeIfPresent :: FilePath -> IO ()
removeIfPresent p = do b <- doesFileExist p; when b $ removeFile p

atomicWrite :: FilePath -> String -> IO ()
atomicWrite path contents = bracket (openTempFile (takeDirectory path) ".publication")
  (\(p,h) -> (hClose h `catch` ignore) >> removeIfPresent p) $ \(p,h) -> do
    hPutStr h contents
    hClose h
    renameFile p path
  where
    ignore :: IOException -> IO ()
    ignore _ = pure ()

validRow :: [String] -> Bool
validRow [n,v,_,h,p] = all (not . null) [n,v,h,p]
validRow _ = False

splitTabs :: String -> [String]
splitTabs s = case break (== '\t') s of (a,[]) -> [a]; (a,_:r) -> a : splitTabs r

watchUsage :: String
watchUsage = "usage: fpr watch <module.fpr> [--once] | [app.fpr] --module <name|name=file.fpr|file.fpr> [--module ...] [--restart-on-change] [-- app-args...]"

-- Explicit logical subscriptions; pinned static imports are never rewritten.
-- Commits store checked source. This supervisor turns those bindings into ready
-- host publications while the app owns notification delivery and adoption.
watchApp :: FilePath -> [ModuleWatch] -> Bool -> [String] -> IO ()
watchApp source specs restart appArgs = do
  tid <- myThreadId
  bracket (installHandler sigTERM (Catch (throwTo tid UserInterrupt)) Nothing)
          (\old -> installHandler sigTERM old Nothing >> pure ()) $
          const (watchAppBody source specs restart appArgs)

-- Each compiler/app subprocess gets an owned process group so interruption
-- also stops compiler/linker descendants, including during startup.
stopChild :: ProcessHandle -> IO ()
stopChild child = do
  pid <- getPid child
  case pid of
    Just p -> signalProcessGroup sigTERM p `catch` ignore
    Nothing -> pure ()
  _ <- waitForProcess child
  pure ()
  where
    ignore :: IOException -> IO ()
    ignore _ = pure ()

runOwned :: FilePath -> [String] -> IO ExitCode
runOwned exe args = bracket (createProcess (proc exe args) {create_group = True})
  (\(_,_,_,child) -> stopChild child) (\(_,_,_,child) -> waitForProcess child)

latestDbHash :: String -> String -> Maybe String
latestDbHash db name =
  case reverse [h | l <- lines db, [n,_,h] <- [words l], n == name] of
    hash : _ -> Just hash
    [] -> Nothing

watchAppBody :: FilePath -> [ModuleWatch] -> Bool -> [String] -> IO ()
watchAppBody source specs restart appArgs = do
  exe <- getExecutablePath
  initialSources <- forM specs $ \mw -> case mwSource mw of
    Just src -> do
      ec <- runOwned exe ["publish", src]
      unless (ec == ExitSuccess) $ exitWith ec
      bytes <- (Just <$> B.readFile src) `catch` unreadable
      pure (mwName mw, bytes)
    Nothing -> do
      ec <- runOwned exe ["publish", "--stored", mwName mw]
      unless (ec == ExitSuccess) $ exitWith ec
      pure (mwName mw, Nothing)
  initDb <- readExisting ".fpr/versions.db"
  let initialHashes = [(mwName mw, latestDbHash initDb (mwName mw)) | mw <- specs]
  journal <- makeAbsolute (".fpr/publications." ++ os ++ "-" ++ arch ++ "-cg" ++ show codegenRev ++ ".tsv")
  root <- makeAbsolute ".fpr"
  bracket (openTempFile root ".watch-app")
          (\(path,h) -> hClose h `catch` ignore >> removeIfPresent path) $ \(path,h) -> do
    hClose h
    original <- B.readFile source
    ec <- runOwned exe ["build", source, "-o", path]
    unless (ec == ExitSuccess) $ exitWith ec
    environment <- getEnvironment
    let launch sourceBytes = do
          outcome <- bracket (createProcess (proc path appArgs) {env = Just (("FPR_RELOAD_JOURNAL", journal) : filter ((/= "FPR_RELOAD_JOURNAL") . fst) environment), create_group = True})
            (\(_,_,_,child) -> stopChild child) $ \(_,_,_,child) -> do
              pid <- getPid child
              putStrLn ("watch: app pid=" ++ maybe "unknown" show pid)
              hFlush stdout
              let loop prevHashes prevSources checked = getProcessExitCode child >>= \status -> case status of
                    Just code -> pure (Left code)
                    Nothing -> do
                      (nextSources, afterSrcHashes) <- pollSources exe specs prevSources prevHashes
                      db <- readExisting ".fpr/versions.db"
                      nextHashes <- mapM (updateStored exe db afterSrcHashes . mwName) specs
                      current <- (Just <$> B.readFile source) `catch` unreadable
                      case current of
                        Just bytes | restart && bytes /= checked -> do
                          rebuilt <- rebuild exe root source path
                          if rebuilt then pure (Right bytes) else threadDelay 100000 >> loop nextHashes nextSources bytes
                        _ -> threadDelay 100000 >> loop nextHashes nextSources checked
              loop initialHashes initialSources sourceBytes
          case outcome of
            Left code -> exitWith code
            Right bytes -> do
              putStrLn "watch: restarting app after checked root change (model resets)"
              hFlush stdout
              launch bytes
    launch original
  where
    ignore :: IOException -> IO ()
    ignore _ = pure ()
    unreadable :: IOException -> IO (Maybe B.ByteString)
    unreadable e = hPutStrLn stderr ("watch: " ++ show e) >> pure Nothing
    rebuild exe root src path = bracket (openTempFile root ".watch-restart")
      (\(tmp,h) -> hClose h `catch` ignore >> removeIfPresent tmp) $ \(tmp,h) -> do
        hClose h
        ec <- runOwned exe ["build", src, "-o", tmp]
        if ec == ExitSuccess then renameFile tmp path >> pure True else do
          hPutStrLn stderr "watch: app rebuild refused; running app remains current"
          hFlush stderr
          pure False
    pollSources _ [] srcState hashState = pure (srcState, hashState)
    pollSources exe (mw : rest) srcState hashState = case mwSource mw of
      Nothing -> pollSources exe rest srcState hashState
      Just src -> do
        let name = mwName mw
            prev = maybe Nothing id (lookup name srcState)
        current <- (Just <$> B.readFile src) `catch` unreadable
        (srcState', hashState') <-
          if current /= prev && current /= Nothing
            then do
              ec <- runOwned exe ["publish", src]
              if ec == ExitSuccess
                then do
                  db <- readExisting ".fpr/versions.db"
                  pure (setAssoc name current srcState, setAssoc name (latestDbHash db name) hashState)
                else do
                  hPutStrLn stderr ("watch: publication refused for " ++ name ++ " (" ++ src ++ "); running app remains on previous image")
                  hFlush stderr
                  pure (setAssoc name current srcState, hashState)
            else pure (srcState, hashState)
        pollSources exe rest srcState' hashState'
    updateStored exe db previous name =
      case latestDbHash db name of
        Nothing -> pure (name, maybe Nothing id (lookup name previous))
        Just hash | lookup name previous == Just (Just hash) -> pure (name, Just hash)
        Just hash -> do
          ec <- runOwned exe ["publish", "--stored", name]
          unless (ec == ExitSuccess) $ do
            hPutStrLn stderr ("watch: publication refused for " ++ name ++ "; retrying committed version")
            hFlush stderr
          pure (name, if ec == ExitSuccess then Just hash else maybe Nothing id (lookup name previous))
    setAssoc k v xs = (k, v) : filter ((/= k) . fst) xs
