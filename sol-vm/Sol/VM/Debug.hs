-- Opt-in interpreter diagnostics. State belongs to a transaction attempt.
-- A tail transfer never keeps a continuation solely for a result log.
module Sol.VM.Debug (Debug, Ticket, configure, enter, returned) where

import Control.Concurrent (ThreadId, myThreadId)
import Control.Concurrent.MVar
import Control.DeepSeq (force)
import Control.Exception (evaluate)
import Control.Monad (when)
import qualified Data.Array as A
import qualified Data.ByteString as BS
import Data.Bits (xor)
import Data.List (intercalate, foldl')
import Data.Word (Word64)
import qualified Data.Map.Strict as M
import Sol.Bytecode (BProg)
import Sol.Val
import System.Environment (lookupEnv)
import System.Exit (die)
import System.IO (hPutStrLn,stderr)
import Text.Read (readMaybe)

data Sample = Every Int | OnChange
type Snapshot = (Word64, String)
data History = History !Integer !Int Snapshot (Maybe Snapshot)
data Debug = Debug String Sample Int (MVar (M.Map ThreadId History))
data Ticket = Ticket Debug ThreadId Integer Bool String

configure :: BProg -> IO (Maybe Debug)
configure prog = do
  target <- lookupEnv "SOL_DEBUG_FN"
  case target of
    Nothing -> pure Nothing
    Just query -> do
      name <- case [n | n <- M.keys prog, n == query || takeWhile (/='@') n == query] of
        [n] -> pure n
        [] -> die ("SOL_DEBUG_FN: no bytecode function " ++ query)
        ns -> die ("SOL_DEBUG_FN: ambiguous " ++ intercalate ", " ns)
      sample <- lookupEnv "SOL_DEBUG_SAMPLE" >>= \mode -> case mode of
        Nothing -> pure OnChange
        Just "on-change" -> pure OnChange
        Just k -> Every <$> positive "SOL_DEBUG_SAMPLE" k
      threshold <- lookupEnv "SOL_DEBUG_STUCK" >>= maybe (pure 1000) (positive "SOL_DEBUG_STUCK")
      Just . Debug name sample threshold <$> newMVar M.empty
  where
    positive key raw = case readMaybe raw of
      Just k | k > 0 -> pure k
      _ -> die (key ++ " requires a positive integer")

-- Fingerprint the whole structural value, retaining only a short preview.
-- Opaque resources and deferred actions must never be evaluated by tracing.
snapshot :: [Value] -> IO Snapshot
snapshot vs = evaluate (force (fingerprint, preview))
  where
    full = fields vs
    fingerprint = foldl' (\h c -> (h `xor` fromIntegral (fromEnum c)) * 1099511628211) 14695981039346656037 full
    preview = case splitAt 256 full of
      (s,[]) -> s
      (s,_) -> s ++ "..."
    fields xs = "[" ++ intercalate "," (map value xs) ++ "]"
    value (VData t v xs) = show t ++ "." ++ show v ++ fields xs
    value (VStr s) = show s
    value (VPap n xs _) = n ++ fields xs
    value (VPVec xs) = "vector" ++ fields (A.elems xs)
    value (VBytes bs) = show (BS.length bs) ++ " bytes " ++ show bs
    value (VCap _) = "<cap>"
    value v = render v

enter :: Debug -> String -> [Value] -> IO (Maybe Ticket)
enter d@(Debug name mode threshold history) fn args
  | fn /= name = pure Nothing
  | otherwise = do
      tid <- myThreadId
      now <- snapshot args
      modifyMVar history $ \m -> do
        let History i streak prev result = M.findWithDefault (History 0 0 (0,"") Nothing) tid m
            j = i+1
            same = if prev == now then streak+1 else 1
            selected = case mode of
              Every k -> j `mod` toInteger k == 0
              OnChange -> now /= prev
            label = prefix name tid j
        when selected (hPutStrLn stderr (label ++ " args=" ++ snd now))
        when (same == threshold) (hPutStrLn stderr (label ++ " possibly stuck: " ++
          show same ++ " consecutive equal snapshots args=" ++ snd now))
        pure (M.insert tid (History j same now result) m, case mode of
          Every _ | not selected -> Nothing
          _ -> Just (Ticket d tid j selected (snd now)))

prefix :: String -> ThreadId -> Integer -> String
prefix name tid j = "[sol debug " ++ name ++ " " ++ show tid ++ " #" ++ show j ++ "]"

returned :: Ticket -> Value -> IO ()
returned (Ticket (Debug name mode _ history) tid j selected args) v = do
  result <- snapshot [v]
  modifyMVar_ history $ \m -> case M.lookup tid m of
    Nothing -> pure m
    Just (History i streak prev old) -> do
      let changed = case mode of OnChange -> Just result /= old; Every _ -> False
      when (selected || changed) (hPutStrLn stderr (prefix name tid j ++ " args=" ++ args ++ " result=" ++ snd result))
      pure (M.insert tid (History i streak prev (Just result)) m)
