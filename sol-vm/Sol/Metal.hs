{-# LANGUAGE CPP #-}
-- Lower verified Sol scalar map SSA into one Metal thread per element.
-- Only the straight-line, single-fuel-tick integer subset is eligible.
module Sol.Metal
  ( Maps, newMaps, registerMap, dispatch, Kernel(..), lowerMap,
    estimate, chooseMetal, Samples(..), emptySamples
  ) where

import qualified Codegen.IR as I
import Control.Monad (guard, when)
import qualified Data.ByteString.Char8 as BS
import Data.Int (Int32, Int64)
import Data.IORef
import Data.List (sort)
import qualified Data.Map.Strict as M
import Data.Word (Word64)
import Data.Bits (countLeadingZeros, finiteBitSize)
import Foreign (Ptr, alloca, peek, withArray)
import Foreign.C
import GHC.Clock (getMonotonicTimeNSec)
import System.Environment (lookupEnv)
import System.Info (arch, os)
import System.IO (stderr)
import Compiler.Switch (envSwitch)

data Kernel = Kernel { source :: BS.ByteString, work :: Int, bytesPerRow :: Int }
  deriving (Eq, Show)

-- int intermediates are widened before arithmetic. Every narrowing is checked.
-- Thread-local failure invalidates the entire output, never the original input.
header :: String
header = unlines
  [ "#include <metal_stdlib>"
  , "using namespace metal;"
  , "inline int narrow(long x, thread bool &bad) {"
  , "  if(x < -2147483648L || x > 2147483647L){bad=true;return 0;} return int(x); }"
  , "inline int floorDiv(int a,int b,thread bool &bad){"
  , "  if(!b || (a == (-2147483647-1) && b == -1)){bad=true;return 0;}"
  , "  return a/b - int((a%b != 0) && ((a<0)!=(b<0))); }"
  , "kernel void solMap(device long *xs [[buffer(0)]], device atomic_uint *fault [[buffer(1)]],"
  , "  constant long *args [[buffer(2)]], uint i [[thread_position_in_grid]]){"
  , "  bool bad=false;"
  ]

lowerMap :: I.Fn -> Maybe Kernel
lowerMap fn = do
  [b] <- pure (I.fnBlocks fn)
  I.TRet result <- pure (I.bTerm b)
  I.Instr Nothing I.OSolFuelTick : body <- pure (I.bInstrs b)
  let ps = I.bParams b
      (caps, rest) = splitAt (length ps - 2) ps
      raw = I.TRaw I.W64
      var (I.VId i) = "v" ++ show i
      bind v expr = "int " ++ var v ++ "=" ++ expr ++ ";"
      narrow x = "narrow(" ++ x ++ ",bad)"
  [(cols,I.TAddr),(idx,t)] <- pure rest
  guard (t == raw && all ((== raw) . snd) caps && length caps <= 32 && length body <= 512)
  let zeros = [v | I.Instr (Just (v,_)) (I.OConstRaw64 0) <- body]
      bases = [v | I.Instr (Just (v,I.TAddr)) (I.OLoadIdx I.TAddr c z) <- body, c == cols, z `elem` zeros]
      capture = [bind v (narrow ("args[" ++ show j ++ "]")) | ((v,_),j) <- zip caps [0::Int ..]]
      arith v I.Div a d = Just (bind v ("floorDiv(" ++ var a ++ "," ++ var d ++ ",bad)"), 8)
      arith v op a d = Just (bind v (narrow ("long(" ++ var a ++ ")" ++ I.arithSymbol op ++ "long(" ++ var d ++ ")")), if op == I.Mul then 2 else 1)
      emit (I.Instr (Just (v,ty)) op) = case op of
        I.OConstRaw64 x | x >= fromIntegral (minBound::Int32), x <= fromIntegral (maxBound::Int32) ->
          Just (bind v ("int(" ++ show x ++ "L)"),0)
        I.OLoadIdx I.TAddr _ _ | v `elem` bases -> Just ("",0)
        I.OLoadIdx _ base ix | ty == raw, base `elem` bases, ix == idx -> Just (bind v (narrow "xs[i]"),0)
        I.OSolArith o a d -> arith v o a d
        I.OSolArithU o a d -> arith v o a d
        _ -> Nothing
      emit _ = Nothing
  rows <- mapM emit body
  let end = "if(bad) atomic_store_explicit(fault,1u,memory_order_relaxed); else xs[i]=" ++ var result ++ ";}"
  pure (Kernel (BS.pack (header ++ unlines (capture ++ map fst rows) ++ end)) (sum (map snd rows)) 16)

-- Nanoseconds. The initial estimate models two host copies and one device
-- read/write. Replace it with measurements for this kernel and size class.
estimate :: Kernel -> Int -> (Double,Double)
estimate k n =
  let rows = fromIntegral n
      ops = fromIntegral (work k)
      bytes = fromIntegral (bytesPerRow k)
  in (rows * (1 + 0.12 * ops + bytes / 40),
      180000 + rows * (bytes / 40 + bytes / 100 + 0.002 * ops))

data Samples = Samples { cpuTimes :: [Double], gpuTimes :: [Double], cooldown :: Int }
  deriving (Show)
emptySamples :: Samples
emptySamples = Samples [] [] 0

-- Store observations normalized by the prior, so nearby sizes can share
-- calibration. Three CPU executions before paying any device startup cost.
chooseMetal :: Kernel -> Int -> Samples -> Bool
chooseMetal k n s =
  let (cpu0,gpu0) = estimate k n
      median xs = sort xs !! (length xs `div` 2)
      cpu = cpu0 * median (cpuTimes s)
      probing = length (gpuTimes s) < 3
      gpu = gpu0 * if probing then 1 else median (gpuTimes s)
      margin = if probing then 0.95 else 0.75
  in n >= 4096 && cooldown s == 0 && length (cpuTimes s) >= 3
     && cpu >= 300000 && gpu < margin * cpu

data Mode = CPU | Auto | Metal deriving (Eq)
data Maps = Maps Mode Bool (IORef (M.Map Int64 Kernel)) (IORef (M.Map (Int64,Int) Samples))

newMaps :: IO Maps
newMaps = do
  enabled <- envSwitch True "SOL_GPU"
  mode <- lookupEnv "SOL_METAL_MAP"
  trace <- envSwitch False "SOL_METAL_TRACE"
  let policy | os /= "darwin" || arch /= "aarch64" || not enabled = CPU
             | mode == Just "metal" = Metal
             | mode == Nothing || mode == Just "auto" = Auto
             | otherwise = CPU
  Maps policy trace <$> newIORef M.empty <*> newIORef M.empty

registerMap :: Maps -> Int64 -> I.Fn -> IO ()
registerMap (Maps mode _ plans _) addr fn = when (mode /= CPU) $
  case lowerMap fn of
    Nothing -> pure ()
    Just k -> atomicModifyIORef' plans (\m -> (M.insert addr k m,()))

#ifdef darwin_HOST_OS
foreign import ccall safe "sol_metal_map" metalMap ::
  CString -> Ptr Int64 -> Ptr Int64 -> CSize -> Ptr Int64 -> CSize -> CInt -> Ptr Word64 -> IO CInt
#else
metalMap :: CString -> Ptr Int64 -> Ptr Int64 -> CSize -> Ptr Int64 -> CSize -> CInt -> Ptr Word64 -> IO CInt
metalMap _ _ _ _ _ _ _ _ = pure 0
#endif

-- True means the caller owes exactly n fuel ticks. A failed dispatch always
-- reruns the ordinary JIT with the original buffers and untouched fuel.
dispatch :: Maps -> Int64 -> Ptr (Ptr Int64) -> Ptr Int64 -> Int -> [Int64] -> IO () -> IO Bool
dispatch (Maps mode trace plans history) addr cols out n extras cpu
  | mode == CPU || (mode == Auto && n < 4096) = cpu >> pure False
  | otherwise = do
      plan <- M.lookup addr <$> readIORef plans
      case plan of
        Nothing -> cpu >> pure False
        Just k -> do
          let key = (addr, finiteBitSize n - countLeadingZeros n)
              (cpu0,gpu0) = estimate k n
              update f = atomicModifyIORef' history (\m -> (M.alter (Just . f . maybe emptySamples id) key m,()))
              logTime label ns = when trace $ BS.hPutStrLn stderr $ BS.pack
                ("[sol-metal] " ++ label ++ " n=" ++ show n ++ " work=" ++ show (work k) ++ " ns=" ++ show ns)
          s <- M.findWithDefault emptySamples key <$> readIORef history
          start <- getMonotonicTimeNSec
          if mode == Metal || chooseMetal k n s
            then do
              input <- peek cols
              (status,elapsed) <- BS.useAsCString (source k) $ \src -> withArray (extras ++ [0]) $ \args -> alloca $ \dt -> do
                code <- metalMap src input out (fromIntegral n) args (fromIntegral (length extras)) (if mode == Auto then 1 else 0) dt
                duration <- if code > 0 then peek dt else pure 0
                pure (code,duration)
              end <- getMonotonicTimeNSec
              if status > 0
                then do
                  let ns = if status == 1 then end-start else elapsed
                  update (\v -> v {gpuTimes = take 7 (fromIntegral ns / gpu0 : gpuTimes v)})
                  logTime (if status == 1 then "metal" else "metal-compile") (end-start)
                  pure True
                else do
                  when (status /= -2) $
                    update (\v -> v {cooldown = if status == -1 then 16 else 1024})
                  logTime (case status of -2 -> "preparing"; -1 -> "range-retry"; _ -> "unavailable") (end-start)
                  cpu >> pure False
            else do
              cpu
              end <- getMonotonicTimeNSec
              update (\v -> v {cpuTimes = take 7 (fromIntegral (end-start) / cpu0 : cpuTimes v), cooldown = max 0 (cooldown v-1)})
              logTime "cpu" (end-start)
              pure False
