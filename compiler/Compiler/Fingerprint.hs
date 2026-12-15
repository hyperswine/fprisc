-- Reinstalling an unchanged compiler should keep native units warm. Cache
-- the full binary digest against filesystem identity, including ctime for
-- replacements that preserve size and modification time.
module Compiler.Fingerprint (compilerFingerprint) where

import Blake3 (blake3Hex)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import System.Directory
import System.Environment (getExecutablePath)
import System.FilePath ((</>))
import System.IO.Error (catchIOError)
import System.Posix.Files
import System.Posix.Process (getProcessID)

compilerFingerprint :: IO String
compilerFingerprint = do
  exe <- getExecutablePath
  s <- getFileStatus exe
  let meta = show (deviceID s, fileID s, fileSize s, modificationTimeHiRes s, statusChangeTimeHiRes s)
      compute = blake3Hex 16 <$> B.readFile exe
  catchIOError (do
    dir <- getXdgDirectory XdgCache "fpr/compiler"
    let path = dir </> blake3Hex 16 (C.pack exe)
    old <- catchIOError (C.lines <$> B.readFile path) (const (pure []))
    case old of
      [m,d] | m == C.pack meta && C.length d == 32 && C.all (`elem` "0123456789abcdef") d -> pure (C.unpack d)
      _ -> do
        key <- compute
        createDirectoryIfMissing True dir
        pid <- getProcessID
        let tmp = path ++ ".tmp-" ++ show pid
        C.writeFile tmp (C.pack (unlines [meta,key]))
        renameFile tmp path
        pure key) (const compute)
