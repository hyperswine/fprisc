{-# LANGUAGE ForeignFunctionInterface #-}
-- Intent: Immutable Haskell wrapper over the C `sol_sha256_*` streaming
-- primitives. Copies the underlying foreign context before every `update` and
-- `finish` so a shared context referenced by an older VM value is never
-- mutated in place.
module Compiler.SHA256 (Context, new, update, finish, bytesHex) where

import qualified Data.ByteString as B
import qualified Data.ByteString.Internal as I
import Data.Word (Word8)
import Foreign.C.Types
import Foreign.ForeignPtr
import Foreign.Marshal.Utils (copyBytes)
import Foreign.Ptr (Ptr, castPtr)
import Numeric (showHex)

data Context = Context (ForeignPtr Word8) Int

foreign import ccall unsafe "sol_sha256_size" contextSize :: IO CSize
foreign import ccall unsafe "sol_sha256_init" initialize :: Ptr Word8 -> IO ()
foreign import ccall safe "sol_sha256_update" updateRaw :: Ptr Word8 -> Ptr Word8 -> CSize -> IO CInt
foreign import ccall unsafe "sol_sha256_finish" finishRaw :: Ptr Word8 -> Ptr Word8 -> IO ()

new :: IO Context
new = do
  size <- fromIntegral <$> contextSize
  p <- mallocForeignPtrBytes size
  withForeignPtr p initialize
  pure (Context p size)

copyContext :: Context -> IO Context
copyContext (Context old size) = do
  p <- mallocForeignPtrBytes size
  withForeignPtr old $ \source -> withForeignPtr p $ \target -> copyBytes target source size
  pure (Context p size)

-- Never mutate a context that may still be referenced by an old VM value.
update :: B.ByteString -> Context -> IO (Either String Context)
update bytes old = do
  context@(Context p _) <- copyContext old
  code <- withForeignPtr p $ \ptr -> B.useAsCStringLen bytes $ \(input,n) -> updateRaw ptr (castPtr input) (fromIntegral n)
  pure (if code == 0 then Right context else Left "SHA-256 length exceeds 2^64-1 bits")

finish :: Context -> IO B.ByteString
finish old = do
  Context p _ <- copyContext old
  I.create 32 (\out -> withForeignPtr p (\ptr -> finishRaw ptr out))

bytesHex :: B.ByteString -> IO String
bytesHex bytes = do
  context <- new
  digest <- update bytes context >>= either fail finish
  pure (concatMap hex (B.unpack digest))
  where
    hex byte = case showHex byte "" of
      [digit] -> ['0', digit]
      digits -> digits
