{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Sol.VM.Actors — green-thread actor runtime shim for the Sol VM sketch tier.
--
-- QOS actor programs (std/mvu apps included) run interpreted here on GHC
-- green threads with per-sender selective receive and arrival-order mailboxes.

module Sol.VM.Actors where

import Control.Concurrent (ThreadId, forkIO, killThread, myThreadId, threadDelay)
import qualified Control.Concurrent
import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newEmptyMVar, newMVar, putMVar, takeMVar, tryPutMVar)
import Control.Exception (AsyncException (ThreadKilled), SomeException, finally, fromException, mask, try)
import Control.Monad (forM, forM_)
import Data.IORef
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import Sol.Diagnostic
import Sol.Hal (mtimeT, vmPanic)
import Sol.Lang (Name)
import Sol.Val
import System.IO.Unsafe (unsafePerformIO)
import System.Timeout (timeout)

-- ---- the actor shim (the sketch tier; docs/2026-08-27-PATHS.md phase 1) ---------------
--
-- QOS actor programs -- std/mvu apps included -- run INTERPRETED here on
-- green threads: spawn forks a GHC thread, an actor id is a plain Int
-- (exactly what typed FPR code stores in models and compares to 0), and
-- each mailbox is a lock+queue in arrival order with per-sender selective
-- receive -- the same visible semantics as actors.c (per-sender FIFO,
-- receiveFrom scans only that sender's messages), minus everything the
-- sketch tier does not owe: no deep copy (values are immutable here), no
-- WCET, no harts.  drop/keep are no-ops (ARC is the native runtime's);
-- Sys.poolReset/memStats are honest zeros; device/reg32 hand out an
-- mtime handle that `read` answers in the native 10MHz tick unit, so
-- MVU frame pacing works on wall clock.
--
-- Wakeup protocol: senders enqueue THEN tryPutMVar the signal, receivers
-- re-scan after every takeMVar -- a message can never be missed, only
-- signalled twice (harmless: the re-scan finds nothing and blocks again).
--
-- A panic inside a spawned actor prints the SOL PANIC line (qos.py fails
-- the run on it) and kills that actor only, like a crashed process; the
-- main thread keeps its own result path.

data ABox = ABox
  { abQ :: MVar [(Int, Value)],
    abSig :: MVar (),
    abTid :: IORef (Maybe ThreadId),
    abDone :: MVar ()
  }

data ActorRuntime = ActorRuntime
  { arReg :: IORef (IM.IntMap ABox),
    arByTid :: IORef (M.Map ThreadId Int),
    arKilled :: IORef (IM.IntMap ()),
    arNext :: IORef Int,
    arAccepts :: IORef (IM.IntMap String) -- what each registered actor takes
  }

newActorRuntime :: IO ActorRuntime
newActorRuntime = ActorRuntime <$> newIORef IM.empty <*> newIORef M.empty <*> newIORef IM.empty <*> newIORef 1 <*> newIORef IM.empty

-- IDs are transaction-local and never reused. Preserve explicit stop reasons
-- for forwarded calls, even after the mailbox has been reclaimed.
deadActor :: ActorRuntime -> Integer -> IO Value
deadActor actors pid = do
  stopped <- IM.member (fromIntegral pid) <$> readIORef (arKilled actors)
  pure (VData 3 1 [VStr (if stopped then "dead actor: killed" else "dead actor")])

newBox :: ActorRuntime -> IO (Int, ABox)
newBox actors = do
  i <- atomicModifyIORef' (arNext actors) (\n -> (n + 1, n))
  q <- newMVar []
  s <- newEmptyMVar
  t <- newIORef Nothing
  done <- newEmptyMVar
  let b = ABox q s t done
  atomicModifyIORef' (arReg actors) (\m -> (IM.insert i b m, ()))
  pure (i, b)

-- the calling thread's actor id, registered on first contact (the main
-- interpreter thread becomes actor 1 the first time it touches the surface)
actorSelf :: ActorRuntime -> IO Int
actorSelf actors = do
  t <- myThreadId
  m <- readIORef (arByTid actors)
  case M.lookup t m of
    Just i -> pure i
    Nothing -> do
      (i, b) <- newBox actors
      writeIORef (abTid b) (Just t)
      atomicModifyIORef' (arByTid actors) (\mm -> (M.insert t i mm, ()))
      pure i

-- spawned actors still running (their box has a thread that is not the
-- asking thread; finished actors deregister themselves). The commit
-- checkpoint asks so it can say, loudly, that effects those actors
-- produce from here land in a dead transaction.
liveSpawnedActors :: ActorRuntime -> IO [Int]
liveSpawnedActors actors = do
  me <- myThreadId
  reg <- readIORef (arReg actors)
  fmap concat . forM (IM.toList reg) $ \(i, b) -> do
    mt <- readIORef (abTid b)
    pure [i | mt /= Just me]

shutdownActorRuntime :: ActorRuntime -> IO ()
shutdownActorRuntime actors = do
  me <- myThreadId
  reg <- readIORef (arReg actors)
  spawned <- fmap concat . forM (IM.elems reg) $ \b -> do
    mt <- readIORef (abTid b)
    pure [(tid, abDone b) | Just tid <- [mt], tid /= me]
  forM_ spawned (killThread . fst)
  forM_ spawned (takeMVar . snd)
  writeIORef (arReg actors) IM.empty
  writeIORef (arByTid actors) M.empty

actorEnqueue :: ActorRuntime -> Int -> Int -> Value -> IO ()
actorEnqueue actors to from m = do
  reg <- readIORef (arReg actors)
  case IM.lookup to reg of
    Nothing -> pure () -- dead (or never-born) target: the message is lost
    Just b -> do
      modifyMVar_ (abQ b) (\q -> pure (q ++ [(from, m)]))
      _ <- tryPutMVar (abSig b) ()
      pure ()

-- Higher-order code can hide a mailbox in a polymorphic environment.
-- Match the native runtime before looking at any queue, even on timeout.
ownMailbox :: ActorRuntime -> Integer -> IO Int
ownMailbox actors handle = do
  i <- actorSelf actors
  if toInteger i == handle then pure i else vmPanic "receive: not the current actor's handle"

actorTake :: ActorRuntime -> Integer -> (Int -> Bool) -> IO Value
actorTake actors me wants = do
  i <- ownMailbox actors me
  reg <- readIORef (arReg actors)
  case IM.lookup i reg of
    Nothing -> vmPanic "receive: the current actor has no mailbox"
    Just b -> loop b
  where
    loop b = do
      r <- modifyMVar (abQ b) $ \q ->
        case break (\(s, _) -> wants s) q of
          (pre, (_, m) : post) -> pure (pre ++ post, Just m)
          _ -> pure (q, Nothing)
      case r of
        Just m -> pure m
        Nothing -> takeMVar (abSig b) >> loop b

-- the deadline receives' wait (runtime/actors.c a_receive_until): take the
-- first queued message `wants` accepts; otherwise Left True once `gone`
-- says the sender ended, Left False once the deadline (absolute
-- Sys.uptimeMs milliseconds) has passed, and between them park on the
-- mailbox signal for no longer than the time left.  A wake that finds
-- nothing (another sender's message, a death elsewhere) re-checks and
-- parks again: no polling interval.
actorTakeUntil :: ActorRuntime -> Integer -> (Int -> Bool) -> IO Bool -> Integer -> IO (Either Bool Value)
actorTakeUntil actors me wants gone deadline = do
  i <- ownMailbox actors me
  reg <- readIORef (arReg actors)
  case IM.lookup i reg of
    Nothing -> vmPanic "receiveUntil: the current actor has no mailbox"
    Just b -> loop b
  where
    loop b = do
      dead <- gone
      r <- modifyMVar (abQ b) $ \q ->
        case break (\(s, _) -> wants s) q of
          (pre, (_, m) : post) -> pure (pre ++ post, Just m)
          _ -> pure (q, Nothing)
      case r of
        Just m -> pure (Right m)
        Nothing
          | dead -> pure (Left True)
          | otherwise -> do
              now <- floor . (* 1e3) <$> getMonotonicTime
              if now >= deadline
                then pure (Left False)
                else do
                  _ <- timeout (fromInteger (min (deadline - now) 1000000) * 1000) (takeMVar (abSig b))
                  loop b

-- Sys.nextId: correlation ids for std/actor call
{-# NOINLINE solNextId #-}
solNextId :: IORef Int
solNextId = unsafePerformIO (newIORef 0)

actorNames :: S.Set Name
actorNames =
  S.fromList
    [ "myself", "spawn", "send", "sendLinear", "sendFrozen", "receive", "receiveFrom", "receiveFromRes", "receiveFromNow", "receiveUntil", "receiveFromUntil", "Sys.nextId", "Sys.actorAccept", "Sys.actorAccepts", "kill", "yield",
      "spawnCap", "spawnCapOn", "spawnOn", "spawnHeap", "Sys.spawnApp", "timeNow",
      "drop", "keep", "device", "reg32", "heapUsed",
      "Sys.poolReset", "Sys.mtime", "Sys.uptimeMs", "Sys.sleepUs", "Sys.logAt", "Sys.memStats", "Sys.memInfo", "Sys.loop"
    ]
    `S.union` handleCasts

-- the typed handles' casts (std/typedactor): a change of type, not of value
handleCasts :: S.Set Name
handleCasts = S.fromList
  [ "Handle.toActor", "Handle.ofActor", "Handle.toSelf", "Handle.ofSelf", "Handle.toMe", "Handle.ofMe",
    "Handle.toAny", "Handle.ofAny", "Handle.toMailbox", "Handle.ofMailbox", "Handle.toReply", "Handle.ofReply", "Handle.message" ]

actorCallWith :: (Value -> Value -> IO Value) -> ActorRuntime -> Name -> [Value] -> IO Value
-- Keep Me opaque when printed. Only the explicit cast exposes its ID.
actorCallWith _ _ "Handle.toMe" [pid] = pure (VData 9005 0 [pid])
actorCallWith _ _ "Handle.ofMe" [VData 9005 0 [pid]] = pure pid
actorCallWith _ _ cast [value] | S.member cast handleCasts = pure value
actorCallWith _ actors "myself" [_] = do
  pid <- actorSelf actors
  pure (VData 9005 0 [VInt (fromIntegral pid)])
actorCallWith applyFn actors "spawn" [f] = do
  (i, b) <- newBox actors
  mask $ \restore -> do
    start <- newEmptyMVar
    tid <- forkIO $ do
      takeMVar start
      t <- myThreadId
      atomicModifyIORef' (arByTid actors) (\mm -> (M.insert t i mm, ()))
      restore
        (do
            r <- try (applyFn f (VInt (fromIntegral i)))
            case r of
              Left e
                | Just ThreadKilled <- fromException e -> pure ()
                | otherwise ->
                    diagnostic ("*** SOL PANIC [actor " ++ show i ++ "]: " ++ show (e :: SomeException) ++ " ***")
              Right _ -> pure ())
        `finally` do
          atomicModifyIORef' (arReg actors) (\m -> (IM.delete i m, ()))
          atomicModifyIORef' (arByTid actors) (\m -> (M.delete t m, ()))
          _ <- tryPutMVar (abDone b) ()
          -- a receiveFromRes waiting on this actor must learn it ended:
          -- wake every mailbox (a spurious wake just re-checks)
          reg <- readIORef (arReg actors)
          forM_ (IM.elems reg) (\ob -> tryPutMVar (abSig ob) ())
          pure ()
    writeIORef (abTid b) (Just tid)
    putMVar start ()
  pure (VInt (fromIntegral i))
-- the mailbox policy / placement / pid variants: this shim's queues are
-- unbounded Haskell channels and its actors are threads, so every one
-- of them is a plain spawn (docs/2026-09-07-MAILBOX.md, docs/2026-08-25-MEMORY.md)
actorCallWith applyFn actors "spawnCap" [_, _, f] = actorCallWith applyFn actors "spawn" [f]
actorCallWith applyFn actors "spawnCapOn" [_, _, _, f] = actorCallWith applyFn actors "spawn" [f]
actorCallWith applyFn actors "spawnOn" [_, f] = actorCallWith applyFn actors "spawn" [f]
actorCallWith applyFn actors "Sys.spawnApp" [f] = actorCallWith applyFn actors "spawn" [f]
-- the heap grant (spawnHeap, std/actor spawnWithHeap) likewise: the shim's
-- actors share the Haskell heap and have no per-actor budget to admit or
-- refuse, so the grant is always Ok and is not enforced
actorCallWith applyFn actors "spawnHeap" [_, f] = (\pid -> VData 3 0 [pid]) <$> actorCallWith applyFn actors "spawn" [f]
actorCallWith _ _ "timeNow" [_] = VInt . round <$> getPOSIXTime
actorCallWith _ _ "Sys.memInfo" [_] = pure (foldr (\x acc -> VData listT 1 [VInt x, acc]) (VData listT 0 []) (replicate 8 0))
actorCallWith _ actors "send" [VInt to, m] = do
  from <- actorSelf actors
  reg <- readIORef (arReg actors)
  if IM.member (fromIntegral to) reg
    then do
      actorEnqueue actors (fromIntegral to) from m
      pure (VData 3 0 [vUnit]) -- Ok Unit: an unbounded queue never refuses
    else pure (VData 3 1 [VStr "dead actor"]) -- send reports delivery, only watchers see the reason
-- sendLinear: MOVE semantics.  In this profile values are immutable
-- Haskell terms, so the move IS a send -- the verb exists for grammar
-- parity with the AOT tiers, where it transfers the message slab
-- (runtime/actors.c a_send_linear) and the checker consumes the arg.
actorCallWith applyFn actors "sendLinear" [to, m] = actorCallWith applyFn actors "send" [to, m]
-- sendFrozen: SHARE semantics; immutable values make sharing == sending.
actorCallWith applyFn actors "sendFrozen" [to, m] = actorCallWith applyFn actors "send" [to, m]
actorCallWith _ actors "receive" [VInt me] = actorTake actors me (const True)
actorCallWith _ actors "receiveFrom" [VInt me, VInt from] = actorTake actors me (== fromIntegral from)
-- Ok m, or Err "dead actor" once `from` has ended with nothing from it queued
actorCallWith _ actors "receiveFromRes" [VInt me, VInt from] = do
  i <- ownMailbox actors me
  reg0 <- readIORef (arReg actors)
  case IM.lookup i reg0 of
    Nothing -> vmPanic "receiveFromRes: the current actor has no mailbox"
    Just b ->
      let loop = do
            gone <- not . IM.member (fromIntegral from) <$> readIORef (arReg actors)
            r <- modifyMVar (abQ b) $ \q ->
              case break (\(sd, _) -> sd == fromIntegral from) q of
                (pre, (_, m) : post) -> pure (pre ++ post, Just m)
                _ -> pure (q, Nothing)
            case r of
              Just m -> pure (VData 3 0 [m])
              Nothing
                | gone -> deadActor actors from
                | otherwise -> takeMVar (abSig b) >> loop
       in loop
actorCallWith _ actors "receiveFromNow" [VInt me, VInt from] = do
  i <- ownMailbox actors me
  reg <- readIORef (arReg actors)
  case IM.lookup i reg of
    Nothing -> vmPanic "receiveFromNow: the current actor has no mailbox"
    Just b -> do
      gone <- not . IM.member (fromIntegral from) <$> readIORef (arReg actors)
      r <- modifyMVar (abQ b) $ \q ->
        case break (\(sd, _) -> sd == fromIntegral from) q of
          (pre, (_, m) : post) -> pure (pre ++ post, Just m)
          _ -> pure (q, Nothing)
      case r of
        Just m -> pure (VData 3 0 [m])
        Nothing | gone -> deadActor actors from
        Nothing -> pure (VData 3 1 [VStr "empty"])
-- Some m | None at the deadline (absolute Sys.uptimeMs milliseconds)
actorCallWith _ actors "receiveUntil" [VInt me, VInt deadline] = do
  r <- actorTakeUntil actors me (const True) (pure False) deadline
  pure $ case r of
    Right m -> VData 7 1 [m]
    Left _ -> VData 7 0 []
-- Ok m | Err "deadline" | Err "dead actor" once `from` ended with nothing queued
actorCallWith _ actors "receiveFromUntil" [VInt me, VInt from, VInt deadline] = do
  r <- actorTakeUntil actors me (== fromIntegral from) (not . IM.member (fromIntegral from) <$> readIORef (arReg actors)) deadline
  case r of
    Right m -> pure (VData 3 0 [m])
    Left True -> deadActor actors from
    Left False -> pure (VData 3 1 [VStr "deadline"])
-- an id is never reused, so a row outlives its actor without harm
actorCallWith _ actors "Sys.actorAccept" [VInt who, VStr text] =
  atomicModifyIORef' (arAccepts actors) $ \m -> case IM.lookup (fromIntegral who) m of
    Just have -> (m, vBool (have == text))
    Nothing -> (IM.insert (fromIntegral who) text m, vBool True)
actorCallWith _ actors "Sys.actorAccepts" [VInt who] =
  VStr . IM.findWithDefault "" (fromIntegral who) <$> readIORef (arAccepts actors)
actorCallWith _ _ "Sys.nextId" [_] = VInt . fromIntegral <$> atomicModifyIORef' solNextId (\n -> (n + 1, n + 1))
actorCallWith _ actors "kill" [VInt i] = do
  reg <- readIORef (arReg actors)
  case IM.lookup (fromIntegral i) reg of
    Nothing -> pure vUnit
    Just b -> do
      mt <- readIORef (abTid b)
      atomicModifyIORef' (arKilled actors) (\m -> (IM.insert (fromIntegral i) () m, ()))
      atomicModifyIORef' (arReg actors) (\m -> (IM.delete (fromIntegral i) m, ()))
      case mt of
        Nothing -> pure ()
        Just tid -> killThread tid >> takeMVar (abDone b)
      pure vUnit
actorCallWith _ _ "yield" [_] = Control.Concurrent.yield >> pure vUnit
actorCallWith _ _ "drop" [_] = pure vUnit
actorCallWith _ _ "keep" [v] = pure v
actorCallWith _ _ "device" [_] = pure (VInt 0)
actorCallWith _ _ "reg32" [_, _] = pure (VData mtimeT 0 [])
actorCallWith _ _ "heapUsed" [_] = pure (VInt 0)
actorCallWith _ _ "Sys.poolReset" [_] = pure (VInt 0)
actorCallWith _ _ "Sys.mtime" [_] = VInt . floor . (* 1e7) <$> getMonotonicTime
actorCallWith _ _ "Sys.uptimeMs" [_] = VInt . floor . (* 1e3) <$> getMonotonicTime
actorCallWith _ _ "Sys.sleepUs" [VInt us] = threadDelay (fromIntegral us) >> pure vUnit
actorCallWith _ _ "Sys.logAt" [VInt h, s] = do
  str <- vsStr s
  putStrLn ("[log@" ++ show h ++ "] " ++ str)
  pure vUnit
actorCallWith _ _ "Sys.memStats" [_] = pure (VData 4 0 [VInt 0, VInt 0])
-- Sys.loop state step: the step again while it answers (True, next), and the
-- state it ends with.  A native build gives each turn its own arena; here the
-- heap is Haskell's, so only the iteration remains.
actorCallWith applyFn _ "Sys.loop" [s0, step] = go s0
  where
    go st = do
      r <- applyFn step st
      case r of
        VData 4 0 [VData b 1 [], next] | b == boolT -> go next
        VData 4 0 [VData b 0 [], final] | b == boolT -> pure final
        _ -> vmPanic "Sys.loop: a step must return (continue, state)"
actorCallWith _ _ g as = vmPanic ("actor shim " ++ g ++ ": bad arguments " ++ show (map render as))
