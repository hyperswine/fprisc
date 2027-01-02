{-# LANGUAGE LambdaCase #-}

-- | The server under @View.liveApp@: the sockets, the threads and the order of
-- events of a Live app run by Sol. sol/lib/live.sol builds what it calls.
--
-- Intent: everything an app or a page can observe -- routes, frames, commands,
-- the store -- is decided on the Sol side, by std/mvu and std/livewire, which
-- the native driver uses too. This side only gives that the shape std/live's
-- actors have, so an app meets the same order of events in both:
--
--   * one turn at a time (`turnLock`), in the order events arrive;
--   * a thread per page that renders for itself, from the newest state, when it
--     is told something changed. A slow page holds up nobody else, and is told
--     once however much changed meanwhile;
--   * what a turn sends to a page goes out before the page's next render, and
--     what it sends to a page that is only just arriving waits for its first.
--
-- A step that fails ends the server with its message, as a register that died
-- does natively: a page must not go on showing a model nothing changes any more.
-- A command or a render that fails is reported, and the rest carries on.
module Sol.WebLive (LiveApp (..), LiveEffect (..), serveLiveApp) where

import Control.Concurrent
import Control.Exception
import Control.Monad (forM_, forever, unless, void, when)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Char (ord)
import Data.IORef
import Data.List (nub)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Network.Socket
import Network.Socket.ByteString (sendAll)
import Sol.Diagnostic (diagnostic)
import Sol.Hal (vmPanic)
import Sol.ScriptIO (ScriptExit (..))
import Sol.Val
import Sol.Web
import System.IO (BufferMode (LineBuffering), hSetBuffering, stdout)
import System.Timeout (timeout)

-- | The app, as functions over its state (whatever sol/lib/live.sol keeps).
data LiveApp = LiveApp
  { liveReady :: Int -> IO (), -- the port it listens on
    livePage :: Int -> String -> Value -> IO (Int, String, String), -- next session, target: status, type, body
    liveInput :: Int -> Int -> String -> IO Value, -- kind, n, text: an event for `liveStep` (below)
    liveStep :: Value -> Value -> IO (Value, [LiveEffect]), -- event, state
    liveFrame :: Int -> [Value] -> Value -> IO ([String], Value), -- session, what it shows (none yet: []), state
    liveSubs :: Value -> IO [(Int, String)], -- (every ms, name)
    liveEvent :: Value -> IO Value -- run a command's work: the event it answers
  }

-- | What a turn asks for.
data LiveEffect
  = Send Int String -- a frame for a page (0: every page)
  | Later Int Value -- after so many ms, run this away from the turn; its answer is an event
  | Stop

-- the kinds of `liveInput`
arrived, heard, left, tick :: Int
arrived = 0 -- n: the session, text: the query its page connected with
heard = 1 -- n: the session, text: one frame
left = 2 -- n: the session
tick = 3 -- n: every ms, text: the name `liveSubs` gave it

data Server = Server
  { newApp :: IO LiveApp, -- one per thread: a VM's fuel and caches are its own
    turnLock :: MVar (),
    current :: IORef Value,
    nextSession :: IORef Int,
    sessions :: IORef (M.Map Int Session),
    tickers :: IORef (S.Set (Int, String)),
    jobs :: IORef (M.Map Int ThreadId),
    nextJob :: IORef Int,
    stopped :: IORef Bool,
    finished :: MVar (Maybe SomeException) -- why it ended: Nothing for `Stop`
  }

data Session = Session
  { queue :: Chan ToPage,
    told :: IORef Bool, -- a Changed is in the queue already
    writerDone :: MVar ()
  }

data ToPage = Changed | Push String | Pong BS.ByteString | Bye

-- the page can no longer be written to: it closed, or its machine went away
data PageGone = PageGone deriving (Show)

instance Exception PageGone

serveLiveApp :: String -> Int -> Value -> [LiveEffect] -> IO LiveApp -> IO ()
serveLiveApp address port state0 effects0 newApp' = do
  hSetBuffering stdout LineBuffering
  server <- Server newApp' <$> newMVar () <*> newIORef state0 <*> newIORef 1 <*> newIORef M.empty
    <*> newIORef S.empty <*> newIORef M.empty <*> newIORef 1 <*> newIORef False <*> newEmptyMVar
  app <- newApp'
  bracket (listenOn address port) close $ \listener -> do
    bound <- socketPort listener
    (do
      liveReady app (fromIntegral bound)
      withMVar (turnLock server) (\_ -> settleTurn server app state0 effects0)
      job server (accepting server listener)
      ended <- takeMVar (finished server)
      -- the pages hear that it stopped; one that no longer reads is not waited for
      readIORef (sessions server) >>= void . timeout 2000000 . mapM_ (readMVar . writerDone)
      mapM_ throwIO ended) `finally` (writeIORef (stopped server) True >> killJobs server)

-- A connection that cannot be taken (no descriptor left, say) is tried again:
-- those that are open will close.
accepting :: Server -> Socket -> IO ()
accepting server listener = forever $
  (accept listener >>= \(conn, _) -> job server (connection server conn `finally` close conn))
    `catch` \e -> diagnostic ("[live] " ++ displayException (e :: IOException)) >> threadDelay 100000

listenOn :: String -> Int -> IO Socket
listenOn address port = handle refused $ do
  -- "" is every interface, as std/tcp has it
  info : _ <- getAddrInfo (Just defaultHints {addrSocketType = Stream}) (Just (if null address then "0.0.0.0" else address)) (Just (show port))
  bracketOnError (openSocket info) close $ \sock -> do
    setSocketOption sock ReuseAddr 1
    bind sock (addrAddress info)
    listen sock maxListenQueue
    pure sock
  where
    refused e = vmPanic ("live: cannot listen on " ++ address ++ ":" ++ show port ++ ": " ++ displayException (e :: IOException))

-- ---- threads ----------------------------------------------------------------

-- a thread that ends with the server, at the latest
job :: Server -> IO () -> IO ()
job server act = mask_ $ do
  n <- atomicModifyIORef' (nextJob server) (\k -> (k + 1, k))
  listed <- newEmptyMVar
  thread <- forkIOWithUnmask $ \unmask ->
    (takeMVar listed >> unmask (reporting server act)) `finally` atomicModifyIORef' (jobs server) (\m -> (M.delete n m, ()))
  atomicModifyIORef' (jobs server) (\m -> (M.insert n thread m, ()))
  putMVar listed ()

killJobs :: Server -> IO ()
killJobs server = readIORef (jobs server) >>= mapM_ killThread . M.elems

-- a failure is said and stays here. Not a kill, which ends the thread, nor
-- Script.exit, which ends the script and so the server
reporting :: Server -> IO () -> IO ()
reporting server act = act `catch` \e -> case (fromException e, fromException e) of
  (Just kill, _) -> throwIO (kill :: SomeAsyncException)
  (_, Just exit@(ScriptExit _)) -> void (tryPutMVar (finished server) (Just (toException exit)))
  _ -> diagnostic ("[live] " ++ displayException (e :: SomeException))

-- ---- turns ------------------------------------------------------------------

-- one event, when its turn comes
turn :: Server -> LiveApp -> Value -> IO ()
turn server app event = inTurn server () (takeTurn server app event)

inTurn :: Server -> a -> IO a -> IO a
inTurn server over act = withMVar (turnLock server) $ \_ -> do
  ended <- readIORef (stopped server)
  if ended then pure over else act

takeTurn :: Server -> LiveApp -> Value -> IO ()
takeTurn server app event = (do
    (state, effects) <- readIORef (current server) >>= liveStep app event
    writeIORef (current server) state
    settleTurn server app state effects) `catch` \e -> case fromException e of
  Just kill -> throwIO (kill :: SomeAsyncException)
  Nothing -> end server (Just e)

settleTurn :: Server -> LiveApp -> Value -> [LiveEffect] -> IO ()
settleTurn server app state effects = do
  stops <- mapM perform effects
  readIORef (sessions server) >>= mapM_ tell . M.elems
  if or stops then end server Nothing else startTickers server app state
  where
    perform = \case
      Send 0 text -> readIORef (sessions server) >>= mapM_ (push text) . M.elems >> pure False
      Send n text -> readIORef (sessions server) >>= mapM_ (push text) . M.lookup n >> pure False
      Later ms work -> do
        job server $ do
          threadDelay (ms * 1000)
          mine <- newApp server
          liveEvent mine work >>= turn server mine
        pure False
      Stop -> pure True
    push text page = writeChan (queue page) (Push text)
    tell page = do
      known <- atomicModifyIORef' (told page) (\t -> (True, t))
      unless known (writeChan (queue page) Changed)

end :: Server -> Maybe SomeException -> IO ()
end server why = do
  writeIORef (stopped server) True
  readIORef (sessions server) >>= mapM_ (\page -> writeChan (queue page) Bye) . M.elems
  void (tryPutMVar (finished server) why)

-- One thread per subscription the app has: it sleeps, asks whether it is still
-- wanted, and ends when it is not. So one dropped and asked for again within
-- its interval keeps its rhythm, as natively.
startTickers :: Server -> LiveApp -> Value -> IO ()
startTickers server app state = do
  running <- readIORef (tickers server)
  wanted <- filter (`S.notMember` running) . nub <$> liveSubs app state
  forM_ wanted $ \which@(ms, name) -> do
    modifyIORef' (tickers server) (S.insert which)
    job server $ do
      mine <- newApp server
      let loop = do
            threadDelay (ms * 1000)
            again <- inTurn server False $ do
              still <- elem which <$> (readIORef (current server) >>= liveSubs mine)
              if still
                then liveInput mine tick ms name >>= takeTurn server mine
                else modifyIORef' (tickers server) (S.delete which)
              pure still
            when again loop
      loop

-- ---- connections ------------------------------------------------------------

-- one request: a page, or the upgrade that opens a session
connection :: Server -> Socket -> IO ()
connection server conn = do
  request <- lines . filter (/= '\r') . utf8Dec <$> recvUntil conn (BC.pack "\r\n\r\n")
  case map words (take 1 request) of
    [_ : target : _]
      | path == "/ws", Just key <- header "Sec-WebSocket-Key" (drop 1 request) -> session server conn key (drop 1 query)
      | path == "/ws" -> respond 400 plain "not a websocket upgrade (no Sec-WebSocket-Key)\n"
      | otherwise -> do
          app <- newApp server
          n <- readIORef (nextSession server)
          (status, mime, body) <- readIORef (current server) >>= livePage app n target
          respond status mime body
      where (path, query) = break (== '?') target
    [] -> pure () -- closed without asking for anything
    _ -> respond 400 plain "bad request\n"
  where
    plain = "text/plain; charset=utf-8"
    respond status mime body = do
      let bytes = utf8Enc body
      sendAll conn $ BC.pack
        ("HTTP/1.1 " ++ show status ++ " " ++ reason status ++ "\r\nContent-Type: " ++ mime ++ "\r\nContent-Length: " ++ show (BS.length bytes)
          ++ "\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n") <> bytes
    reason :: Int -> String
    reason = \case 200 -> "OK"; 400 -> "Bad Request"; 403 -> "Forbidden"; 404 -> "Not Found"; 410 -> "Gone"; 500 -> "Internal Server Error"; _ -> "Status"

-- this thread reads the page's frames; another writes what the page is sent
session :: Server -> Socket -> String -> String -> IO ()
session server conn key query = do
  let accepted = b64encode (sha1 (map (fromIntegral . ord) (key ++ wsGUID)))
  sendAll conn (BC.pack ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accepted ++ "\r\n\r\n"))
  app <- newApp server
  page <- Session <$> newChan <*> newIORef False <*> newEmptyMVar
  -- A page is among the sessions before its first turn, so what that turn sends
  -- to it is kept, and the turn itself tells it to draw its first page.
  opened <- inTurn server Nothing $ do
    sid <- atomicModifyIORef' (nextSession server) (\n -> (n + 1, n))
    modifyIORef' (sessions server) (M.insert sid page)
    liveInput app arrived sid query >>= takeTurn server app
    pure (Just sid)
  forM_ opened $ \sid -> do
    -- n: the number of the next text frame on this socket. Each is acknowledged by
    -- its number once its turn is over (std/livewire doneFrame, as std/live's
    -- Settle): what that turn told the page to draw is ahead of the
    -- acknowledgement in the page's queue, so the page has the change first.
    let listenToPage n = (try (wsReceiveText (writeChan (queue page) . Pong) conn) :: IO (Either IOException (Maybe String))) >>= \case
          Right (Just text) -> do
            reporting server (liveInput app heard sid text >>= turn server app)
            writeChan (queue page) (Push ("{\"done\":" ++ show n ++ "}"))
            listenToPage (n + 1)
          _ -> pure ()
        hang = try (shutdown conn ShutdownBoth) :: IO (Either IOException ())
    -- however the writer ends, the socket goes with it, which ends this reader too
    job server ((writer server conn sid page `catch` \PageGone -> pure ()) `finally` (hang >> putMVar (writerDone page) ()))
    listenToPage (1 :: Int)
    inTurn server () $ do
      modifyIORef' (sessions server) (M.delete sid)
      liveInput app left sid "" >>= takeTurn server app
    writeChan (queue page) Bye
    void (timeout 2000000 (readMVar (writerDone page)))

-- what one page is sent, in order. Until its first page is drawn, what was
-- pushed to it is kept, and follows that page
writer :: Server -> Socket -> Int -> Session -> IO ()
writer server conn sid page = newApp server >>= \app -> arriving app []
  where
    send = toPage . mapM_ (wsSendText conn)
    toPage act = act `catch` \e -> const (throwIO PageGone) (e :: IOException)
    arriving app held = readChan (queue page) >>= \case
      Changed -> do
        (frames, shown) <- draw app []
        send (frames ++ reverse held)
        showing app shown
      Push text -> arriving app (text : held)
      other -> control other (arriving app held)
    showing app shown = readChan (queue page) >>= \case
      Changed -> do
        -- a render that fails is said, and leaves the page as it is
        next <- newIORef ([], shown)
        reporting server (draw app [shown] >>= writeIORef next)
        (frames, after) <- readIORef next
        send frames
        showing app after
      Push text -> send [text] >> showing app shown
      other -> control other (showing app shown)
    -- told is cleared before the state is read, so a change after that asks again
    draw app before = writeIORef (told page) False >> readIORef (current server) >>= liveFrame app sid before
    control message go = case message of
      Pong payload -> toPage (sendAll conn (wsPong payload)) >> go
      _ -> toPage (sendAll conn (BS.pack [0x88, 2, 0x03, 0xE9])) -- close: 1001, going away
