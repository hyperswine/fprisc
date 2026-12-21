-- | The optional verifier sees only finite graphs and numbered propositions.
-- A subprocess failure, a truncated response or a bad witness is inconclusive.
module SRS.Spot (checkProperty, request, parseReply) where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, evaluate, finally, onException, try)
import Control.Monad (when)
import Control.Monad.Except (throwError)
import Control.Monad.IO.Class (liftIO)
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import System.Directory (doesFileExist)
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>),takeDirectory)
import System.IO (hClose, hGetContents', hPutStr)
import System.Process (CreateProcess(..), StdStream(..), proc, terminateProcess, waitForProcess, withCreateProcess)
import Text.Read (readMaybe)
import SRS.Engine
import SRS.Graph
import SRS.Syntax

request :: Graph -> Valuation -> [String] -> Formula -> String
request g obs names property = unlines $
  [unwords ["srs-spot-v1",show (IM.size g),show (length edges),show (length names)]]
  ++ [bits (obs IM.! i) | i <- IM.keys g] ++ edges ++ [renderF property]
  where
    edges = [show i ++ " " ++ show dest | (i,v) <- IM.toAscList g, (_,dest) <- outgoing v]
    bits set | null names = "-"
             | otherwise = [if S.member p set then '1' else '0' | p <- names]
    table = M.fromList (zip names [0::Int ..])
    renderF (AP name) = "p" ++ show (table M.! name)
    renderF (Truth x) = if x then "1" else "0"
    renderF (Not a) = "!(" ++ renderF a ++ ")"
    renderF (Next a) = "X(" ++ renderF a ++ ")"
    renderF (And a b) = binary "&" a b
    renderF (Or a b) = binary "|" a b
    renderF (Until a b) = binary "U" a b
    binary op a b = "(" ++ renderF a ++ " " ++ op ++ " " ++ renderF b ++ ")"

parseReply :: String -> Either Problem (Maybe Lasso)
parseReply raw = case words raw of
  ["verified"] -> Right Nothing
  ("violated":p:c:xs)
    | Just plen <- index p, Just clen <- index c
    , plen >= 0, clen > 0, plen + clen <= 1000000
    , length xs == plen + clen, Just ids <- traverse index xs ->
        Right (Just (Lasso (take plen ids) (drop plen ids)))
  _ -> Left (Inconclusive "malformed Spot response")
  where
    index token
      | not (null token), length token <= 7, all (\c -> c >= '0' && c <= '9') token =
          readMaybe token :: Maybe Int
      | otherwise = Nothing

helper :: IO FilePath
helper = do
  override <- lookupEnv "SRS_SPOT"
  case override of
    Just path -> pure path
    Nothing -> do
      dir <- takeDirectory <$> getExecutablePath
      let local = dir </> "srs-spot"
      installed <- doesFileExist local
      pure (if installed then local else "srs-spot")

-- The caller bounds the entire verification, including graph construction.
checkProperty :: Engine -> Graph -> Formula -> Action (Maybe [String])
checkProperty eng graph f = do
  let names = S.toAscList (atoms f)
  -- Reject frames that cannot fit the helper protocol before constructing
  -- the bit matrix or opening the process.
  when (IM.size graph > 1000000 || length names > 4096 ||
        sum (map (length . outgoing) (IM.elems graph)) > 10000000)
    (throwError (Inconclusive "Spot graph or proposition limit"))
  obs <- valuation eng graph names
  binary <- liftIO helper
  response <- liftIO (try (runHelper binary (request graph obs names f)))
  case response of
    Left err -> throwError (Inconclusive ("cannot run srs-spot (set SRS_SPOT): " ++ show (err :: IOException)))
    Right (ExitFailure n,_,err) -> throwError (Inconclusive ("Spot exited " ++ show n ++ ": " ++ take 512 err))
    Right (ExitSuccess,out,_) -> do
      result <- either throwError pure (parseReply out)
      mapM (replay eng graph f) result

-- Run the Spot helper and terminate/reap it if an async exception (such as
-- --timeout-ms) aborts the check.
runHelper :: FilePath -> String -> IO (ExitCode, String, String)
runHelper binary input =
  withCreateProcess (proc binary []) { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe } $ \mIn mOut mErr ph ->
    case (mIn, mOut, mErr) of
      (Just hIn, Just hOut, Just hErr) ->
        (do
          outVar <- newEmptyMVar
          errVar <- newEmptyMVar
          _ <- forkIO (hGetContents' hOut >>= evaluate >>= putMVar outVar)
          _ <- forkIO (hGetContents' hErr >>= evaluate >>= putMVar errVar)
          _ <- try (hPutStr hIn input) :: IO (Either IOException ())
          _ <- try (hClose hIn) :: IO (Either IOException ())
          out <- takeMVar outVar
          err <- takeMVar errVar
          code <- waitForProcess ph
          pure (code, out, err))
        `onException` (terminateProcess ph >> waitForProcess ph)
        `finally` (mapM_ (\h -> try (hClose h) :: IO (Either IOException ())) [hIn, hOut, hErr])
      _ -> ioError (userError "failed to open pipes for srs-spot")
