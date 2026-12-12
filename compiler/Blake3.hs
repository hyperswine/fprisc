{-# LANGUAGE ForeignFunctionInterface #-}

-- BLAKE3 (the vendored portable C implementation, compiler/cbits/blake3) and
-- the module hash built on it.
--
-- A module's identity is the first 128 bits of BLAKE3 over the UTF-8 bytes of
-- its printed, position-free AST (Modules.hashAST, Sol.Mod.hashAST; what is
-- position-free: Frontend.Traverse.identityTops), written
-- as 32 lower-case hex digits. Inside the compiler the hash is those 32 digits
-- (`name@hash` program names, the module table); where a person reads or
-- writes it -- a pin, `fpr commit`, `.fpr/versions.db`, a lock file -- it
-- carries the `b3:` tag (showModuleHash, readModuleHash).  A store blob is
-- .fpr/store/b3-<hash>.fpr (storeBlobName: no colon in a file name).
module Blake3
  ( blake3,
    blake3Hex,
    moduleHashHex,
    moduleHashDigits,
    showModuleHash,
    readModuleHash,
    PinForm (..),
    pinForm,
    storeBlobName,
  )
where

import qualified Data.ByteString as B
import qualified Data.ByteString.Unsafe as BU
import qualified Data.ByteString.UTF8 as U
import Data.Char (isHexDigit, isUpper)
import Data.Word (Word8)
import Foreign.C.Types (CSize (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (Ptr, castPtr)
import Numeric (showHex)
import System.IO.Unsafe (unsafeDupablePerformIO)

foreign import ccall unsafe "fpr_blake3"
  c_fpr_blake3 :: Ptr Word8 -> CSize -> Ptr Word8 -> CSize -> IO ()

-- the first n bytes of BLAKE3's extendable output (32 is the standard hash)
blake3 :: Int -> B.ByteString -> B.ByteString
blake3 n input = unsafeDupablePerformIO $
  BU.unsafeUseAsCStringLen input $ \(p, len) ->
    allocaBytes n $ \out -> do
      c_fpr_blake3 (castPtr p) (fromIntegral len) out (fromIntegral n)
      B.packCStringLen (castPtr out, n)

blake3Hex :: Int -> B.ByteString -> String
blake3Hex n = concatMap hex2 . B.unpack . blake3 n
  where
    hex2 w = let s = showHex w "" in if length s < 2 then '0' : s else s

moduleHashDigits :: Int
moduleHashDigits = 32

-- the module hash of a printed AST: 128 bits, 32 hex digits, untagged
moduleHashHex :: String -> String
moduleHashHex = blake3Hex (moduleHashDigits `div` 2) . U.fromString

-- how a person writes a module hash
showModuleHash :: String -> String
showModuleHash h = "b3:" ++ h

-- the store blob of a module: `.fpr/store/b3-HASH.fpr` (no ':' in file names)
storeBlobName :: String -> FilePath
storeBlobName h = "b3-" ++ h ++ ".fpr"

-- What follows `#` in a pin.
data PinForm
  = PinB3 String -- `b3:` and 32 hex digits: the hash
  | PinLegacy String -- 16 hex digits: a pre-1.0 FNV-1a-64 module hash
  | PinBad String -- anything else
  deriving (Eq, Show)

pinForm :: String -> PinForm
pinForm s = case s of
  'b' : '3' : ':' : h | length h == moduleHashDigits, all hexLower h -> PinB3 h
  _ | length s == 16, all hexLower s -> PinLegacy s
  _ -> PinBad s
  where
    hexLower c = isHexDigit c && not (isUpper c)

-- the hash in a tagged string, if it is one
readModuleHash :: String -> Maybe String
readModuleHash s = case pinForm s of
  PinB3 h -> Just h
  _ -> Nothing
