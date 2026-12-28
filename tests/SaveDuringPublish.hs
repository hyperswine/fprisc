-- Intent: a scratch source that is saved while its publication runs
-- (compiler/Commit.hs, compiler/Publish.hs).  `fpr watch` publishes on every
-- save and a publication takes a second or more, so this is an everyday event,
-- and it used to be able to leave a project that no later commit would touch.
--
-- The commit half makes the save itself, at the commit's own two points
-- (Commit.commitAt), so that no case waits on a clock:
--   after the hash, before the check    SourceMoved, nothing written: a refusal
--                                       with exit 1 for `fpr commit`, and run
--                                       again by the publisher
--   after the check, before the store   committed, and the store holds the text
--                                       that was hashed, never the later save
-- The second case used to file the later text under the earlier hash: a stored
-- source that no loader accepts, behind which every further commit was refused.
-- A dependency's stored source had the same fault, and is never written twice.
--
-- The watcher half is the rule for which bytes count as tried once a publisher
-- has answered (Publish.publishRead), and the stamp that tells whether the
-- file was written in the meantime (Publish.stampOf).
--
-- The checker's notes, and the diagnostics of the one text that is meant not
-- to pass it, go to standard error as they do from fpr.
module Main where

import Blake3 (showModuleHash, storeBlobName)
import Commit (CommitPoint (..), SourceMoved (..), commitAt, commitMain, commitWith)
import Control.Concurrent (threadDelay)
import Control.Exception (Handler (..), bracket, catches)
import Control.Monad (unless, when)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.UTF8 as U
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M
import GHC.IO.Encoding (setLocaleEncoding, utf8)
import Modules (ModUnit (..), loadModule)
import Publish (publishRead, settledCommit, stampOf)
import System.Directory
import System.Environment (setEnv, unsetEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.Files (setFileMode)
import System.Posix.Temp (mkdtemp)

require :: Bool -> String -> IO ()
require ok message = unless ok (error message)

-- a reloadable view module, as tests/livereload_web.fpr loads one
view :: String -> String
view tag = "profile base.\nrenderLabel : Int -> String .\nrenderLabel n = \"" ++ tag ++ ":count={n}\".\n"

-- An editor's save: the new text replaces the file.  (A write in place from
-- this process would also be refused by GHC's own file locks, which another
-- program's save never meets: the checker leaves a lazy read of the file open.)
save :: FilePath -> String -> IO ()
save path text = writeFile (path ++ ".saving") text >> renameFile (path ++ ".saving") path

-- the module hash of `text` as the file `name`, taken in a folder of its own
hashOf :: FilePath -> FilePath -> String -> IO String
hashOf scratch name text = do
  dir <- mkdtemp (scratch </> "hash-")
  writeFile (dir </> name) text
  loadedHash (dir </> name)

loadedHash :: FilePath -> IO String
loadedHash path = do
  cache <- newIORef M.empty
  loaded <- loadModule cache [] path
  either (\why -> error (path ++ " does not load: " ++ why)) (pure . muHash) loaded

-- how a commit ended
data Ended = Committed | Moved | Exited ExitCode deriving (Eq, Show)

ended :: IO () -> IO Ended
ended commit = (Committed <$ commit) `catches` [Handler (\(SourceMoved {}) -> pure Moved), Handler (pure . Exited)]

-- an editor that saves `text` when a commit of view.fpr reaches `point`
savingAt :: CommitPoint -> String -> CommitPoint -> IO ()
savingAt point text reached = when (reached == point) (save "view.fpr" text)

nothingWritten :: String -> IO ()
nothingWritten label = do
  versions >>= \db -> require (null db) (label ++ ": versions were recorded: " ++ show db)
  storeNames >>= \names -> require (null names) (label ++ ": the store was written: " ++ show names)

-- the version database's lines, read whole: the next commit appends to it
versions :: IO [String]
versions = do
  present <- doesFileExist ".fpr/versions.db"
  if present then lines . BC.unpack <$> B.readFile ".fpr/versions.db" else pure []

storeNames :: IO [FilePath]
storeNames = do
  present <- doesDirectoryExist ".fpr/store"
  if present then listDirectory ".fpr/store" else pure []

blob :: String -> FilePath
blob hash = ".fpr/store" </> storeBlobName hash

-- the stored source of `hash` is `text`, byte for byte, and loads as `hash`
holds :: String -> String -> String -> IO ()
holds label hash text = do
  bytes <- B.readFile (blob hash)
  require (bytes == U.fromString text) (label ++ ": the store holds other text under #" ++ hash ++ ": " ++ show bytes)
  again <- loadedHash (blob hash)
  require (again == hash) (label ++ ": the stored source of #" ++ hash ++ " loads as #" ++ again)

commitChecks :: FilePath -> IO ()
commitChecks scratch = do
  -- \233 is e-acute: a stored source keeps its bytes, not only its ASCII
  let [v1, v2, v3, v4] = map view ["v1", "v2", "v3 \233", "v4"]
  [h2, h3, h4] <- mapM (hashOf scratch "view.fpr") [v2, v3, v4]
  work <- mkdtemp (scratch </> "project-")
  withCurrentDirectory work $ do
    -- a save between the hash and the check
    save "view.fpr" v1
    moved <- ended (commitAt (savingAt Hashed v2) ["view.fpr"])
    require (moved == Moved) ("a save before the check: the commit ended as " ++ show moved)
    nothingWritten "a save before the check"
    -- `fpr commit` refuses it as it refuses anything: exit 1 (v1.0 semantics, section 7)
    save "view.fpr" v1
    refused <- ended (commitWith (savingAt Hashed v2) ["view.fpr"])
    require (refused == Exited (ExitFailure 1)) ("a save before the check: the command ended as " ++ show refused)
    nothingWritten "a save before the check, as the command"
    -- ... and the command it names, run again, commits what the file holds now
    again <- ended (commitMain ["view.fpr"])
    require (again == Committed) ("the commit after a refused one ended as " ++ show again)
    versions >>= \db -> require (db == ["view v1.0 " ++ showModuleHash h2]) ("the commit after a refused one recorded " ++ show db)
    holds "the commit after a refused one" h2 v2
    -- a save between the check and the store
    save "view.fpr" v3
    late <- ended (commitAt (savingAt Checked v4) ["view.fpr"])
    require (late == Committed) ("a save after the check: the commit ended as " ++ show late)
    versions >>= \db -> require (drop 1 db == ["view v1.1 " ++ showModuleHash h3]) ("a save after the check: recorded " ++ show db)
    holds "a save after the check" h3 v3
    doesFileExist (blob h4) >>= \there -> require (not there) "a save after the check: the later text was stored too"
    -- ... and the project goes on: the later text is the next version
    next <- commitMain ["view.fpr"] >> versions
    require (drop 2 next == ["view v1.2 " ++ showModuleHash h4]) ("the version after a save during a commit: recorded " ++ show next)
    holds "the version after a save during a commit" h4 v4
    storeNames >>= \names -> require (all ("b3-" `isPrefixOf`) names) ("left in the store: " ++ show names)

-- The publisher runs a commit that met a save again by itself, and so answers
-- for the later text.  Any other refusal is the commit's own and passes through
-- once: caught here too, it would be asked again for ever.
settledChecks :: FilePath -> IO ()
settledChecks scratch = do
  let [v1, v2] = map view ["v1", "v2"]
  h2 <- hashOf scratch "view.fpr" v2
  work <- mkdtemp (scratch </> "project-")
  withCurrentDirectory work $ do
    save "view.fpr" v1
    runs <- newIORef (0 :: Int)
    let savingOnce reached = when (reached == Hashed) $ do
          earlier <- atomicModifyIORef' runs (\n -> (n + 1, n))
          when (earlier == 0) (save "view.fpr" v2)
    settled <- ended (settledCommit (commitAt savingOnce ["view.fpr"]))
    require (settled == Committed) ("a save during the publisher's commit: it ended as " ++ show settled)
    readIORef runs >>= \n -> require (n == 2) ("a save during the publisher's commit: the commit ran " ++ show n ++ " times, not twice")
    versions >>= \db -> require (db == ["view v1.0 " ++ showModuleHash h2]) ("a save during the publisher's commit: recorded " ++ show db)
    holds "a save during the publisher's commit" h2 v2
    save "view.fpr" "profile base.\nrenderLabel : Int -> String .\nrenderLabel n = 1 + \"not a number\".\n"
    broken <- ended (settledCommit (commitAt (const (pure ())) ["view.fpr"]))
    require (broken == Exited (ExitFailure 1)) ("a text the checker refuses: the publisher's commit ended as " ++ show broken)
    versions >>= \db -> require (length db == 1) ("a text the checker refuses: recorded " ++ show db)

-- A module that pins a scratch dependency brings that dependency's source into
-- the store under its hash, and only once: no later commit writes it again.
dependencyCheck :: FilePath -> IO ()
dependencyCheck scratch = do
  let helper factor = "profile base.\nscale : Int -> Int .\nscale n = n * " ++ show (factor :: Int) ++ ".\n"
  pinned <- hashOf scratch "helper.fpr" (helper 2)
  let user = "profile base.\nH = use \"helper#" ++ showModuleHash pinned ++ "\".\nrenderLabel : Int -> String .\nrenderLabel n = \"d:count={H.scale n}\".\n"
  work <- mkdtemp (scratch </> "project-")
  withCurrentDirectory work $ do
    save "helper.fpr" (helper 2)
    save "view.fpr" user
    done <- ended (commitAt (\reached -> when (reached == Checked) (save "helper.fpr" (helper 3))) ["view.fpr"])
    require (done == Committed) ("a dependency saved after the check: the commit ended as " ++ show done)
    holds "a dependency saved after the check" pinned (helper 2)

watchChecks :: FilePath -> IO ()
watchChecks scratch = do
  let file = scratch </> "stamp.fpr"
      bytes = Just (BC.pack "A")
      inPlaceSave = B.writeFile file (BC.pack "A")
      -- what the watcher has on record after a publisher that did `meanwhile`
      -- and answered `code`
      after meanwhile code = do
        before <- stampOf file
        publishRead (meanwhile >> pure code) file before bytes
  inPlaceSave
  untouched <- after (pure ()) ExitSuccess
  require (untouched == (ExitSuccess, bytes)) "published, file untouched: its bytes are tried"
  refusedUntouched <- after (pure ()) (ExitFailure 1)
  require (refusedUntouched == (ExitFailure 1, bytes)) "refused, file untouched: its bytes are tried"
  -- the same bytes saved again: only the stamp can tell, and it does
  written <- after (save file "A") ExitSuccess
  require (written == (ExitSuccess, Nothing)) "published, file saved meanwhile: nothing is tried"
  refusedWritten <- after (save file "A") (ExitFailure 1)
  require (refusedWritten == (ExitFailure 1, Nothing)) "refused, file saved meanwhile: nothing is tried"
  first <- stampOf file
  require (first /= Nothing) "a file has a stamp"
  _ <- B.readFile file
  stampOf file >>= \now -> require (now == first) "reading a file is not a save"
  setFileMode file 0o600
  stampOf file >>= \now -> require (now == first) "a new permission is not a save"
  -- A save in place shows in the time of the last write.  The pause is longer
  -- than the kernel's clock tick, which is all that Linux stamps a file with.
  threadDelay 50000
  inPlaceSave
  inPlace <- stampOf file
  require (inPlace /= first) "the same bytes saved in place are a save"
  -- A save that replaces the file needs no pause: it is another file.
  B.writeFile (file ++ ".new") (BC.pack "A")
  renameFile (file ++ ".new") file
  replaced <- stampOf file
  require (replaced /= inPlace) "the same bytes saved by replacing the file are a save"
  removeFile file
  stampOf file >>= \now -> require (now == Nothing) "no file, no stamp"

main :: IO ()
main = do
  -- as fpr's own main does: a source is UTF-8 whatever the locale says
  setLocaleEncoding utf8
  home <- getCurrentDirectory
  here <- doesFileExist (home </> "core" </> "prelude.fpr")
  require here "run from the repository root, as cabal test does: the toolchain under test is the checkout"
  setEnv "FPR_HOME" home
  unsetEnv "FPR_PATH"
  tmp <- getTemporaryDirectory
  bracket (mkdtemp (tmp </> "save-during-publish.")) removePathForcibly $ \scratch -> do
    setEnv "XDG_CACHE_HOME" (scratch </> "cache")
    commitChecks scratch
    settledChecks scratch
    dependencyCheck scratch
    watchChecks scratch
  putStrLn "a save during a publication: OK"
