-- Intent: the @fpr srs@ command. 'main' parses arguments, runs one command
-- under its limits and maps the outcome to an exit status: 0 done, 1 a
-- validated violation, 2 invalid input, 3 inconclusive. The reference matcher
-- is the default engine and @--engine vm@ selects the Sol VM.
module SRS.Main (main, simulate, replayTrace, Options(..), options) where

import Control.Exception (IOException, catch, evaluate)
import Control.Monad (forM, unless, when)
import Control.Monad.Except (catchError, runExceptT, throwError)
import Control.Monad.IO.Class (liftIO)
import Data.Bits (shiftR,xor)
import qualified Data.IntMap.Strict as IM
import Data.Word (Word64)
import System.Exit (exitWith, ExitCode(..))
import System.IO (hPutStrLn, stderr, readFile')
import System.Timeout (timeout)
import Text.Read (readMaybe)
import SRS.Syntax
import SRS.Engine
import SRS.Bytecode (withVM)
import SRS.Graph
import SRS.Spot (checkProperty)

usage :: String
usage = unlines
  [ "fpr srs run MODEL.srs"
  , "fpr srs trace MODEL.srs [--seed N]"
  , "fpr srs replay MODEL.srs TRACE"
  , "fpr srs check MODEL.srs"
  , "Options: --engine ref|vm (default ref) --reductions N --work N --timeout-ms N"
  , "         --steps N (run, trace, replay) or --states N (check)"
  , "Checking requires srs-spot. Set SRS_SPOT to select the helper."
  ]

data Options = Options { useVM :: Bool, seed :: Word64, bounds :: Limits }

options :: String -> [String] -> Either String Options
options cmd = parse (Options False 0 defaults)
  where
    parse o [] = Right o
    parse o ("--engine":"ref":rest) = parse o { useVM=False } rest
    parse o ("--engine":"vm":rest) = parse o { useVM=True } rest
    parse o ("--seed":arg:rest) | cmd=="trace", Just n <- readMaybe arg :: Maybe Integer,
      n >= 0, n <= toInteger (maxBound :: Word64) = parse o { seed=fromInteger n } rest
    parse o (key:arg:rest)
      | Just value <- readMaybe arg :: Maybe Integer, value>=0, value<=100000000 = do
        let lim = bounds o
            n = fromInteger value
        lim' <- case key of
          "--steps" | cmd /= "check" -> Right lim {steps=n}
          "--states" | cmd == "check" -> Right lim {states=n}
          "--reductions" -> Right lim {reductions=n}
          "--work" -> Right lim {work=n}
          "--timeout-ms" | n>0 -> Right lim {timeoutMs=n}
          _ -> Left ("invalid option for " ++ cmd ++ ": " ++ key)
        parse o {bounds=lim'} rest
    parse _ args = Left ("invalid arguments: " ++ unwords args ++ "\n" ++ usage)

-- SplitMix64 with fixed constants and Word64 overflow for portable traces.
draw :: Word64 -> Int -> (Int,Word64)
draw s n = (fromIntegral (z `mod` fromIntegral n),next)
  where
    next = s + 0x9e3779b97f4a7c15
    mix x k m = (x `xor` (x `shiftR` k)) * m
    a = mix next 30 0xbf58476d1ce4e5b9
    b = mix a 27 0x94d049bb133111eb
    z = b `xor` (b `shiftR` 31)

-- No seed means deterministic first-edge simulation. A trace can be a
-- bounded sample, whereas run must actually reach a terminal state.
simulate :: Engine -> Maybe Word64 -> Action [String]
simulate eng sampling = do
  root <- initialState eng
  go 0 root sampling ["0 init " ++ render root]
  where
    cap = steps (limits eng)
    finish t rows status = case sampling of
      Nothing -> pure [render t]
      Just s -> pure (unwords ["srs-trace-v1",show s,show cap] : reverse (status:rows))
    go i t rng rows = do
      choices <- successors eng t
      case choices of
        [] -> finish t rows "terminal"
        _ | i==cap -> case rng of
              Nothing -> throwError (Inconclusive ("step limit " ++ show cap))
              Just _ -> finish t rows "sample limit"
          | otherwise -> do
              let (index,next) = case rng of
                    Nothing -> (0,Nothing)
                    Just s -> let (k,s') = draw s (length choices) in (k,Just s')
                  (r,u) = choices !! index
                  row = unwords [show (i+1),show (rid r),"[" ++ label r ++ "]",render u]
                  -- Only a trace keeps its rows. Settle that at every step:
                  -- an open question would hold on to every state of a run.
                  kept = if rng == Nothing then [] else row:rows
              kept `seq` go (i+1) u next kept

replayTrace :: Engine -> String -> Action ()
replayTrace eng text = case lines text of
  header:_ | ["srs-trace-v1",s,n] <- words header
           , Just initialSeed <- readMaybe s, Just cap <- readMaybe n
           , cap >= 0, cap <= steps (limits eng) -> do
    expected <- simulate (eng {limits=(limits eng) {steps=cap}}) (Just initialSeed)
    unless (lines text == expected) (throwError (Invalid "trace differs from the model or seed"))
  _ -> throwError (Invalid "invalid trace or recorded step limit exceeds --steps")

dispatch :: String -> Options -> Maybe FilePath -> Engine -> Action (Int,[String])
dispatch cmd opts file eng = case cmd of
  "check" -> do
    let checks = properties (model eng)
    when (null checks) (throwError (Invalid "no check clauses"))
    graph <- explore eng
    let summary = show (IM.size graph) ++ " states, " ++ show (sum (map (length . outgoing) (IM.elems graph))) ++ " edges"
    -- An inconclusive property must not hide the verdicts of the others.
    -- An invalid model still stops the whole check.
    answers <- forM checks $ \(name,f) -> do
      let verdict = do
            result <- checkProperty eng graph f
            pure $ case result of
              Nothing -> (0,["VERIFIED " ++ name])
              Just rows -> (1,("VIOLATED " ++ name):rows)
      verdict `catchError` \problem -> case problem of
        Inconclusive why -> pure (3,["INCONCLUSIVE " ++ name ++ ": " ++ why])
        Invalid _ -> throwError problem
    -- A validated violation is definite, so it decides the status first.
    let codes = map fst answers
        status | 1 `elem` codes = 1
               | 3 `elem` codes = 3
               | otherwise = 0 :: Int
    pure (status,summary:concatMap snd answers)
  "replay" | Just path <- file -> do
    contents <- liftIO (readFile' path)
    replayTrace eng contents
    pure (0,["REPLAY OK"])
  "trace" -> (,) 0 <$> simulate eng (Just (seed opts))
  "run" -> (,) 0 <$> simulate eng Nothing
  _ -> throwError (Invalid usage)

main :: [String] -> IO ()
main args = catch startCommand ioProblem
  where
    startCommand = case args of
      ["--help"] -> putStr usage
      "replay":path:trace:rest -> run "replay" path (Just trace) rest
      cmd:path:rest | cmd `elem` ["run","trace","check"] -> run cmd path Nothing rest
      _ -> abort (Invalid usage)
    run cmd path trace flags = do
      opts <- either (abort . Invalid) pure (options cmd flags)
      let lim = bounds opts
      result <- timeout (timeoutMs lim * 1000) $ runExceptT $ do
        m <- liftIO (loadModel path) >>= either (throwError . Invalid) pure
        let execute fn = runExceptT (dispatch cmd opts trace (Engine m fn lim))
        answer <- liftIO (if useVM opts then withVM m execute else execute reference)
        (failed,rows) <- either throwError pure answer
        _ <- liftIO (evaluate (sum (map length rows)))
        pure (failed,rows)
      case result of
        Nothing -> abort (Inconclusive "time limit")
        Just (Left problem) -> abort problem
        Just (Right (status,rows)) -> do
          mapM_ putStrLn rows
          when (status /= 0) (exitWith (ExitFailure status))
    ioProblem :: IOException -> IO ()
    ioProblem err = abort (Invalid (show err))
    abort :: Problem -> IO a
    abort problem = case problem of
      Invalid msg -> hPutStrLn stderr ("ERROR " ++ msg) >> exitWith (ExitFailure 2)
      Inconclusive msg -> hPutStrLn stderr ("INCONCLUSIVE " ++ msg) >> exitWith (ExitFailure 3)
