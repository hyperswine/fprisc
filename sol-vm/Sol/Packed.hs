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
import Data.Word (Word8,Word16)
import Foreign.C.Types
import Foreign.Ptr (Ptr, castPtr, ptrToIntPtr)
import Foreign.Marshal.Array (peekArray, pokeArray)
import GHC.Float (double2Float,float2Double)
import Sol.Val (Value(..),listT)
import Compiler.Switch (envSwitch)

foreign import ccall safe "sol_ml_train" trainAdam ::
  CInt -> CInt -> CInt -> CInt -> CInt -> CInt -> Float ->
  Ptr Float -> Ptr Float -> Ptr Float -> Ptr Float -> Ptr Float -> Ptr Float -> Ptr Float -> IO CInt
foreign import ccall safe "sol_ml_dense" dense ::
  CInt -> CInt -> CInt -> CInt -> CInt -> Ptr Float -> Ptr Float -> Ptr Float ->
  Ptr Float -> Ptr Float -> Ptr Float -> IO CInt
foreign import ccall safe "sol_ml_mm" mm :: CInt -> CInt -> CInt -> Ptr Float -> Ptr Float -> Ptr Float -> IO CInt
foreign import ccall safe "sol_ml_mmt" mmt :: CInt -> CInt -> CInt -> CInt -> Ptr Float -> Ptr Float -> Ptr Float -> IO CInt
foreign import ccall safe "sol_ml_adam" adam ::
  CSize -> Float -> Float -> Float -> Ptr Float -> Ptr Float -> Ptr Float -> Ptr Float -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_fill" fill :: CSize -> Float -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_bias" bias :: CSize -> CSize -> Ptr Float -> Ptr Float -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_sum" total :: Ptr Float -> CSize -> IO Float
foreign import ccall unsafe "sol_ml_bfloat" narrow :: Float -> Word16
foreign import ccall unsafe "sol_ml_widen" widen :: Word16 -> Float
foreign import ccall safe "sol_ml_pack" pack :: CSize -> Ptr Float -> Ptr Word16 -> IO ()
foreign import ccall safe "sol_ml_unpack" unpack :: CSize -> Ptr Word16 -> Ptr Float -> IO ()
foreign import ccall safe "sol_ml_bytes" widenBytes :: CSize -> Ptr Word8 -> Ptr Float -> IO ()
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
  , ("Packed.bytes",1,"Bytes -> Bytes")
  , ("Packed.fill",2,"Int -> F32 -> Bytes")
  , ("Packed.bias",4,"Int -> Int -> Bytes -> Bytes -> Bytes")
  , ("Packed.sum",1,"Bytes -> F32")
  , ("Packed.trainAdam",13,"Int -> Int -> Int -> Int -> Int -> Int -> F32 -> Bytes -> Bytes -> Bytes -> Bytes -> Bytes -> Bytes -> Bytes")
  , ("Packed.dense",10,"Int -> Int -> Int -> Int -> Int -> Bytes -> Bytes -> Bytes -> Bytes -> Bytes -> Bytes")
  , ("Packed.mm",5,"Int -> Int -> Int -> Bytes -> Bytes -> Bytes")
  , ("Packed.mmt",6,"Int -> Int -> Int -> Int -> Bytes -> Bytes -> Bytes")
  , ("Packed.adam",7,"F32 -> F32 -> F32 -> Bytes -> Bytes -> Bytes -> Bytes -> Bytes")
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
run "Packed.bytes" [VBytes x] =
  BU.unsafeUseAsCString x $ \p -> output (4*toInteger (B.length x)) (widenBytes (fromIntegral (B.length x)) (castPtr p))
run "Packed.fill" [VInt n,VNum x] = do
  check (dimension n)
  output (4*n) (fill (fromInteger n) (double2Float x))
run "Packed.bias" [VInt m,VInt n,VBytes x,VBytes b] = do
  check (all dimension [m,n] && 4*m*n == toInteger (B.length x) && 4*n == toInteger (B.length b))
  borrow x $ \p -> borrow b $ \q -> output (4*m*n) (bias (fromInteger m) (fromInteger n) p q)
run "Packed.sum" [VBytes x] = do
  n <- elements 4 x
  VNum . float2Double <$> borrow x (\p -> total p n)
run "Packed.trainAdam" [VInt m,VInt k,VInt h,VInt n,VInt op,VInt steps,VNum rate,
                         VBytes x,VBytes y,VBytes w,VBytes b,VBytes v,VBytes c] = do
  let dims = [m,k,h,n,steps]
      fits a len = toInteger (B.length a) == 4*len
      bytes = 4*((k+1)*h+(h+1)*n)
      alpha = double2Float rate
  check (all dimension dims && all (>0) dims && (op == 1 || op == 2))
  check (alpha > 0 && not (isInfinite alpha) && bytes <= toInteger (maxBound :: Int))
  check (fits x (m*k) && fits y (m*n) && fits w (k*h) && fits b h && fits v (h*n) && fits c n)
  -- Empty bytes request the reference implementation. Real models are nonempty.
  mode <- lookupEnv "SOL_ML_BACKEND"
  if mode == Just "cpu" then pure (VBytes B.empty) else
    borrow x $ \px -> borrow y $ \py -> borrow w $ \pw -> borrow b $ \pb ->
    borrow v $ \pv -> borrow c $ \pc ->
    fmap VBytes $ BI.createAndTrim (fromInteger bytes) $ \out -> do
      rc <- trainAdam (fromInteger m) (fromInteger k) (fromInteger h) (fromInteger n)
                      (fromInteger op) (fromInteger steps) alpha px py pw pb pv pc (castPtr out)
      when (rc < 0) $ ioError (userError "Sol ML: GLES Adam training unavailable or failed")
      pure (if rc == 0 then 0 else fromInteger bytes)
run "Packed.dense" [VInt m,VInt k,VInt h,VInt n,VInt op,VBytes x,VBytes w,VBytes b,VBytes v,VBytes c] = do
  check (all dimension [m,k,h,n] && h > 0 && op >= 0 && op <= 2)
  let fits a len = toInteger (B.length a) == 4*len
  check (fits x (m*k) && fits w (k*h) && fits b h && fits v (h*n) && fits c n)
  check (4*m*h <= toInteger (maxBound :: Int))
  borrow x $ \px -> borrow w $ \pw -> borrow b $ \pb -> borrow v $ \pv -> borrow c $ \pc ->
    output (4*m*(if n == 0 then h else n)) $ \out -> do
      trace <- envSwitch False "SOL_ML_TRACE"
      backend <- dense (fromInteger m) (fromInteger k) (fromInteger h) (fromInteger n)
                       (fromInteger op) px pw pb pv pc out
      when (backend < 0) $ ioError (userError "Sol ML: dense allocation or GLES dispatch failed")
      when trace $ do
        let mode = case backend of { 1 -> "metal"; 2 -> "gles"; _ -> "cpu" }
        hPutStrLn stderr ("[sol-ml] dense " ++ show (m,k,h,n,op) ++ " " ++ mode)
run "Packed.mm" [VInt m,VInt k,VInt n,VBytes x,VBytes y] = do
  check (all dimension [m,k,n] && 4*m*k == toInteger (B.length x) && 4*k*n == toInteger (B.length y))
  borrow x $ \p -> borrow y $ \q -> output (4*m*n) $ \r -> do
    trace <- envSwitch False "SOL_ML_TRACE"
    start <- if trace then getMonotonicTimeNSec else pure 0
    backend <- mm (fromInteger m) (fromInteger k) (fromInteger n) p q r
    when (backend < 0) $ ioError (userError "Sol ML: GLES 3.1 matrix product failed or unavailable")
    when trace $ do
      end <- getMonotonicTimeNSec
      let mode = case backend of { 1 -> "metal"; 2 -> "gles"; _ -> "cpu" }
      hPutStrLn stderr ("[sol-ml] " ++ show m ++ "x" ++ show k ++ "x" ++ show n ++
                        " " ++ mode ++ " ns=" ++ show (end-start))
-- Form 1 stores the left operand as k by m, form 2 the right as n by k.
run "Packed.mmt" [VInt form,VInt m,VInt k,VInt n,VBytes x,VBytes y] = do
  check ((form == 1 || form == 2) && all dimension [m,k,n])
  check (4*m*k == toInteger (B.length x) && 4*k*n == toInteger (B.length y))
  borrow x $ \p -> borrow y $ \q -> output (4*m*n) $ \r -> do
    backend <- mmt (fromInteger form) (fromInteger m) (fromInteger k) (fromInteger n) p q r
    when (backend < 0) $ ioError (userError "Sol ML: transposed matrix product failed or unavailable")
-- Weights, gradient and both moments in; new weights and moments out, joined.
run "Packed.adam" [VNum rate,VNum cm,VNum cv,VBytes w,VBytes g,VBytes m,VBytes v] = do
  check (all ((== B.length w) . B.length) [g,m,v])
  n <- elements 4 w
  borrow w $ \pw -> borrow g $ \pg -> borrow m $ \pm -> borrow v $ \pv ->
    output (12*toInteger n) (adam n (double2Float rate) (double2Float cm) (double2Float cv) pw pg pm pv)
run "Packed.unary" [VInt op,VNum alpha,VBytes x] = do
  check (op >= 0 && op <= 5)
  n <- elements 4 x
  borrow x $ \p -> output (4*toInteger n) (unary (fromInteger op) n p (double2Float alpha))
run "Packed.binary" [VInt op,VBytes x,VBytes y] = do
  check (op >= 0 && op <= 4 && B.length x == B.length y)
  n <- elements 4 x
  borrow x $ \p -> borrow y $ \q -> output (4*toInteger n) (binary (fromInteger op) n p q)
run "Packed.rows" [VInt op,VInt m,VInt n,VBytes x] = do
  check (op >= 0 && op <= 4 && all dimension [m,n] && 4*m*n == toInteger (B.length x) && (op < 2 || op == 4 || n > 0))
  let size = if op == 0 then m else if op == 4 then n else m*n
  if n == 0 && op == 0 then pure (VBytes (B.replicate (fromInteger (4*m)) 0))
  else borrow x $ \p -> output (4*size) (rows (fromInteger op) (fromInteger m) (fromInteger n) p)
run _ _ = ioError (userError "invalid Packed arguments")
