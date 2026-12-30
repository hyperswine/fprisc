{-# LANGUAGE CPP #-}
module Sol.Parallel (parallelBudget, parallelLease, Maps, newMaps, register, dispatch, lanesFor) where

import qualified Codegen.IR as I
import qualified Control.Concurrent
import Control.Concurrent.MVar
import Control.Exception (bracket)
import Control.Monad (when)
import Data.Int (Int64)
import Data.IORef
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M
import Foreign.Ptr
import Foreign.Storable (peek, poke)
import GHC.Conc (getNumProcessors)
import GHC.Environment (getFullArgs)
import System.Environment (lookupEnv)
import System.Info (os, arch)
import System.IO (hPutStrLn, stderr)
import System.IO.Unsafe (unsafePerformIO)
import Text.Read (readMaybe)
import Compiler.Switch (envSwitch)

-- A nonblocking lease bounds simultaneous chunks across actors and nested calls.
{-# NOINLINE parallelLease #-}
parallelLease :: MVar ()
parallelLease = unsafePerformIO (newMVar ())

-- Respect an explicit RTS capability budget, including -N1. With the
-- normal single-capability startup, enable extra cores only on a real batch.
{-# NOINLINE parallelBudget #-}
parallelBudget :: Int
parallelBudget = unsafePerformIO $ do
  args <- getFullArgs
  defaults <- maybe [] words <$> lookupEnv "GHCRTS"
  let flags _ [] = []
      flags _ ("--RTS":_) = []
      flags _ ("+RTS":xs) = flags True xs
      flags _ ("-RTS":xs) = flags False xs
      flags active (x:xs) = [x | active] ++ flags active xs
  if any ("-N" `isPrefixOf`) (defaults ++ flags False args)
    then Control.Concurrent.getNumCapabilities
    else getNumProcessors

-- Zero selects automatic scheduling. An explicit lane count is for comparisons.
data Maps = Maps Int Bool (IORef (M.Map Int64 (Int,Int)))

newMaps :: IO Maps
newMaps = do
  mode <- lookupEnv "SOL_MAP_CORES"
  trace <- envSwitch False "SOL_PAR_TRACE"
  let limit | os /= "darwin" || arch /= "aarch64" = 1
            | mode == Nothing || mode == Just "auto" = 0
            | otherwise = maybe 1 (max 1) (mode >>= readMaybe)
  Maps limit trace <$> newIORef M.empty

register :: Maps -> Int64 -> Int -> String -> I.Program -> IO ()
register (Maps limit _ plans) addr cols sym prog =
  -- Exclude recursive calls and helpers. System worker stacks are smaller
  -- than the VM stack. No arbitrary Sol closure crosses this boundary.
  case M.elems (M.delete sym prog) of
    [fn] | limit /= 1, cols <= 32, [b] <- I.fnBlocks fn,
           I.TRet _ <- I.bTerm b,
           I.Instr Nothing I.OSolFuelTick : body <- I.bInstrs b,
           length body <= 512, all local body ->
      atomicModifyIORef' plans (\m -> (M.insert addr (cols,sum (map cost body)) m,()))
    _ -> pure ()
  where
    local (I.Instr _ I.OCall{}) = False
    local (I.Instr _ I.OSolFuelTick) = False
    local _ = True
    cost (I.Instr _ op) = case op of
      I.OSolArith I.Div _ _ -> 8
      I.OSolArith I.Mul _ _ -> 2
      I.OSolArith{} -> 1
      I.OF64Bin I.FDiv _ _ -> 8
      I.OF64Bin{} -> 1
      _ -> 0

-- M4 crossover bands, see docs/2026-12-15-SOL-MAP-CORES.md.
-- Lists also pay for the serial conversion to and from raw words.
lanesFor :: Int -> Int -> Int -> Int -> Int
lanesFor budget cols work n
  | n < 4096 || (cols == 0 && (work < 80 || n < 16384)) = 1
  | units < 320000 = 1
  | units < 600000 = min budget 2
  | units < 1200000 && work < 80 = min budget 4
  | otherwise = min budget 10
  where
    units = n * (12 + work)

#ifdef darwin_HOST_OS
foreign import ccall safe "hj_parallel_map" parallelMap ::
  Int64 -> Ptr Int64 -> Ptr Int64 -> Ptr Int64 -> Int -> Int -> Int -> IO Int64
#else
parallelMap :: Int64 -> Ptr Int64 -> Ptr Int64 -> Ptr Int64 -> Int -> Int -> Int -> IO Int64
parallelMap _ _ _ _ _ _ _ = pure 0
#endif

dispatch :: Maps -> Int64 -> Ptr Int64 -> Ptr Int64 -> Ptr Int64 -> Ptr Int64 -> Int -> IO Int64 -> IO Int64
dispatch (Maps limit trace plans) addr fuel extras input output n serial
  | limit == 1 || (limit == 0 && n < 4096) = serial
  | otherwise = do
      plan <- M.lookup addr <$> readIORef plans
      case plan of
        Nothing -> serial
        Just (cols,work) -> do
          let lanes = if limit == 0 then lanesFor parallelBudget cols work n
                      else minimum [limit,parallelBudget,32,n]
          if lanes < 2 then serial else
            bracket (tryTakeMVar parallelLease) (mapM_ (putMVar parallelLease)) $ \lease ->
              case lease of
                Nothing -> serial
                Just () -> do
                  ok <- parallelMap addr extras input output n lanes cols
                  when trace $ hPutStrLn stderr ("[sol native-map] lanes=" ++ show lanes ++ " n=" ++ show n ++ " work=" ++ show work ++ " ok=" ++ show ok)
                  if ok == 0 then serial else do
                    f <- peek fuel
                    poke fuel (f - fromIntegral n)
                    pure (fromIntegral n)
