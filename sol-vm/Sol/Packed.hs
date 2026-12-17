{-# LANGUAGE ForeignFunctionInterface #-}
-- Packed storage is immutable. Never retain a pointer after a call, including
-- GPU calls. Validate even direct calls from scripts with forged buffers.
module Sol.Packed (api, run) where

import Control.Monad (unless,when)
import GHC.Clock (getMonotonicTimeNSec)
import System.Environment (lookupEnv)
import System.IO (hPutStrLn,stderr)
import qualified Data.ByteString as B
import qualified Data.ByteString.Internal as BI
import qualified Data.ByteString.Unsafe as BU
import Data.Word (Word16)
import Foreign.C.Types
import Foreign.Ptr (Ptr, castPtr, ptrToIntPtr)
import Foreign.Marshal.Array (peekArray, pokeArray)
import GHC.Float (double2Float,float2Double)
import Sol.Val (Value(..),listT)

foreign import ccall safe "sol_ml_mm" mm :: CInt -> CInt -> CInt -> Ptr Float -> Ptr Float -> Ptr Float -> IO CInt
foreign import ccall safe "sol_ml_fill" fill :: CSize -> Float -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_bias" bias :: CSize -> CSize -> Ptr Float -> Ptr Float -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_sum" total :: Ptr Float -> CSize -> IO Float
foreign import ccall unsafe "sol_ml_bfloat" narrow :: Float -> Word16
foreign import ccall unsafe "sol_ml_widen" widen :: Word16 -> Float
foreign import ccall safe "sol_ml_pack" pack :: CSize -> Ptr Float -> Ptr Word16 -> IO ()
foreign import ccall safe "sol_ml_unpack" unpack :: CSize -> Ptr Word16 -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_unary" unary :: CInt -> CSize -> Ptr Float -> Float -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_binary" binary :: CInt -> CSize -> Ptr Float -> Ptr Float -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_rows" rows :: CInt -> CSize -> CSize -> Ptr Float -> Ptr Float -> IO ()

api :: [(String,Int,String)]
api =
  [ ("Packed.bfloat",1,"F32 -> Int")
  , ("Packed.widen",1,"Int -> F32")
  , ("Packed.floats",1,"List F32 -> Bytes")
  , ("Packed.values",1,"Bytes -> List F32")
  , ("Packed.pack",1,"Bytes -> Bytes")
  , ("Packed.unpack",1,"Bytes -> Bytes")
  , ("Packed.fill",2,"Int -> F32 -> Bytes")
  , ("Packed.bias",4,"Int -> Int -> Bytes -> Bytes -> Bytes")
  , ("Packed.sum",1,"Bytes -> F32")
  , ("Packed.mm",5,"Int -> Int -> Int -> Bytes -> Bytes -> Bytes")
  , ("Packed.unary",3,"Int -> F32 -> Bytes -> Bytes")
  , ("Packed.binary",3,"Int -> Bytes -> Bytes -> Bytes")
  , ("Packed.rows",4,"Int -> Int -> Int -> Bytes -> Bytes")
  ]

check :: Bool -> IO ()
check ok = unless ok $ ioError (userError "*** SOL PANIC: invalid packed tensor size, operation or data ***")

-- Bytes.slice can start at an unaligned address.
borrow :: B.ByteString -> (Ptr a -> IO b) -> IO b
borrow bytes f = BU.unsafeUseAsCString bytes $ \p ->
  if ptrToIntPtr p `mod` 4 == 0 then f (castPtr p)
  else BU.unsafeUseAsCString (B.copy bytes) (f . castPtr)

output :: Integer -> (Ptr a -> IO ()) -> IO Value
output bytes write = do
  check (bytes >= 0 && bytes <= toInteger (maxBound :: Int))
  if bytes == 0 then pure (VBytes B.empty)
  else VBytes <$> BI.create (fromInteger bytes) (write . castPtr)

elements :: Int -> B.ByteString -> IO CSize
elements width x = do
  check (B.length x `mod` width == 0)
  pure (fromIntegral (B.length x `div` width))

dimension :: Integer -> Bool
dimension x = x >= 0 && x <= toInteger (maxBound :: CInt)

run :: String -> [Value] -> IO Value
run "Packed.bfloat" [VNum x] = pure (VInt (toInteger (narrow (double2Float x))))
run "Packed.widen" [VInt x] = do
  check (x >= 0 && x <= 65535)
  pure (VNum (float2Double (widen (fromInteger x))))
run "Packed.floats" [xs] = do
  vals <- collect [] xs
  output (4*toInteger (length vals)) (\p -> pokeArray p vals)
  where
    collect acc (VData t 0 []) | t == listT = pure (reverse acc)
    collect acc (VData t 1 [VNum x,rest]) | t == listT = collect (double2Float x:acc) rest
    collect _ _ = ioError (userError "Packed.floats expects List F32")
run "Packed.values" [VBytes x] = do
  n <- elements 4 x
  vals <- borrow x (peekArray (fromIntegral n))
  pure (foldr (\v vs -> VData listT 1 [VNum (float2Double v),vs]) (VData listT 0 []) vals)
run "Packed.pack" [VBytes x] = do
  n <- elements 4 x
  borrow x $ \p -> output (2*toInteger n) (pack n p)
run "Packed.unpack" [VBytes x] = do
  n <- elements 2 x
  borrow x $ \p -> output (4*toInteger n) (unpack n p)
run "Packed.fill" [VInt n,VNum x] = do
  check (dimension n)
  output (4*n) (fill (fromInteger n) (double2Float x))
run "Packed.bias" [VInt m,VInt n,VBytes x,VBytes b] = do
  check (all dimension [m,n] && 4*m*n == toInteger (B.length x) && 4*n == toInteger (B.length b))
  borrow x $ \p -> borrow b $ \q -> output (4*m*n) (bias (fromInteger m) (fromInteger n) p q)
run "Packed.sum" [VBytes x] = do
  n <- elements 4 x
  VNum . float2Double <$> borrow x (\p -> total p n)
run "Packed.mm" [VInt m,VInt k,VInt n,VBytes x,VBytes y] = do
  check (all dimension [m,k,n] && 4*m*k == toInteger (B.length x) && 4*k*n == toInteger (B.length y))
  borrow x $ \p -> borrow y $ \q -> output (4*m*n) $ \r -> do
    trace <- (== Just "1") <$> lookupEnv "SOL_ML_TRACE"
    start <- if trace then getMonotonicTimeNSec else pure 0
    backend <- mm (fromInteger m) (fromInteger k) (fromInteger n) p q r
    when trace $ do
      end <- getMonotonicTimeNSec
      let mode = if backend == 1 then "metal" else "cpu"
      hPutStrLn stderr ("[sol-ml] " ++ show m ++ "x" ++ show k ++ "x" ++ show n ++
                        " " ++ mode ++ " ns=" ++ show (end-start))
run "Packed.unary" [VInt op,VNum alpha,VBytes x] = do
  check (op >= 0 && op <= 5)
  n <- elements 4 x
  borrow x $ \p -> output (4*toInteger n) (unary (fromInteger op) n p (double2Float alpha))
run "Packed.binary" [VInt op,VBytes x,VBytes y] = do
  check (op >= 0 && op <= 4 && B.length x == B.length y)
  n <- elements 4 x
  borrow x $ \p -> borrow y $ \q -> output (4*toInteger n) (binary (fromInteger op) n p q)
run "Packed.rows" [VInt op,VInt m,VInt n,VBytes x] = do
  check (op >= 0 && op <= 3 && all dimension [m,n] && 4*m*n == toInteger (B.length x) && (op < 2 || n > 0))
  let size = if op == 0 then m else m*n
  if n == 0 && op == 0 then pure (VBytes (B.replicate (fromInteger (4*m)) 0))
  else borrow x $ \p -> output (4*size) (rows (fromInteger op) (fromInteger m) (fromInteger n) p)
run _ _ = ioError (userError "invalid Packed arguments")
