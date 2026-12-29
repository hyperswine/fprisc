{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Sol.VM.Actors — green-thread actor runtime shim for the Sol VM sketch tier.
--
-- QOS actor programs (std/mvu apps included) run interpreted here on GHC
-- green threads with per-sender selective receive and arrival-order mailboxes.

module Sol.VM.Actors where

import Control.Concurrent (ThreadId, forkIO, killThread, myThreadId, threadDelay)
import qualified Control.Concurrent
import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newEmptyMVar, newMVar, putMVar, readMVar, takeMVar, tryPutMVar)
import Control.Exception (AsyncException (ThreadKilled), SomeException, finally, fromException, mask, try)
import Control.Monad (forM, forM_)
import Data.IORef
import Data.List (stripPrefix)
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Time.Clock.POSIX (getPOSIXTime)
import GHC.Clock (getMonotonicTime)
import Sol.Diagnostic
import Sol.Hal (mtimeT, vmPanic)
import Sol.Lang (Name)
import Sol.Val
import System.IO.Error (ioeGetErrorString, isUserError)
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
-- main thread keeps its own result path. Whoever waits on the actor hears
-- "dead actor: " and the panic's text, as natively: std/supervisor takes a
-- bare "dead actor" for one that returned.

data ABox = ABox
  { abQ :: MVar [(Int, Value)],
    abSig :: MVar (),
    abTid :: IORef (Maybe ThreadId),
    abClaimed :: IORef Bool,
    abDone :: MVar ()
  }

data ActorRuntime = ActorRuntime
  { arReg :: IORef (IM.IntMap ABox),
    arByTid :: IORef (M.Map ThreadId Int),
    arFailed :: IORef (IM.IntMap String), -- why each actor that did not return ended
    arNext :: IORef Int,
    arAccepts :: IORef (IM.IntMap String) -- what each registered actor takes
  }

newActorRuntime :: IO ActorRuntime
newActorRuntime = ActorRuntime <$> newIORef IM.empty <*> newIORef M.empty <*> newIORef IM.empty <*> newIORef 1 <*> newIORef IM.empty

-- IDs are transaction-local and never reused. Preserve explicit stop reasons
-- for forwarded calls, even after the mailbox has been reclaimed.
deadActor :: ActorRuntime -> Integer -> IO Value
deadActor actors pid = do
  why <- IM.lookup (fromIntegral pid) <$> readIORef (arFailed actors)
  pure (VData 3 1 [VStr (maybe "dead actor" ("dead actor: " ++) why)])

-- the first reason stands: a panic racing a kill is one or the other
endedBy :: ActorRuntime -> Int -> String -> IO ()
endedBy actors i why = atomicModifyIORef' (arFailed actors) (\m -> (IM.insertWith (\_ first -> first) i why m, ()))

-- a panic's own text, without the wrapping vmPanic and IOException print
panicText :: SomeException -> String
panicText e = dropEnd " ***" (dropStart "*** SOL PANIC: " text)
  where
    text = case fromException e of
      Just io | isUserError io -> ioeGetErrorString io
      _ -> show e
    dropStart p s = maybe s id (stripPrefix p s)
    dropEnd p s = maybe s reverse (stripPrefix (reverse p) (reverse s))

newBox :: ActorRuntime -> IO (Int, ABox)
newBox actors = do
  i <- atomicModifyIORef' (arNext actors) (\n -> (n + 1, n))
  q <- newMVar []
  s <- newEmptyMVar
  t <- newIORef Nothing
  done <- newEmptyMVar
  claimed <- newIORef False
  let b = ABox q s t claimed done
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
  forM_ spawned (readMVar . snd)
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

-- An answer to a request, or the note that the request moved on: a pair of its
-- own kind (runtime/fpr.h FPR_ANSWER, FPR_MOVED). Only Handle.await gives one to
-- a program.
isMarked :: Value -> Bool
isMarked (VData 4 mark _) = mark /= 0
isMarked _ = False

-- The first message from a sender `wants` accepts, taken out of the queue. An
-- actor that receives waits for no answer, so one met on the way is late: it is
-- dropped, or the program would read it as a message of its own type.
takeFirst :: ABox -> (Int -> Bool) -> IO (Maybe Value)
takeFirst b wants = modifyMVar (abQ b) (pure . go id)
  where
    go kept (entry@(from, m) : rest)
      | not (wants from) = go (kept . (entry :)) rest
      | isMarked m = go kept rest
      | otherwise = (kept rest, Just m)
    go kept [] = (kept [], Nothing)

actorTake :: ActorRuntime -> Integer -> (Int -> Bool) -> IO Value
actorTake actors me wants = do
  i <- ownMailbox actors me
  reg <- readIORef (arReg actors)
  case IM.lookup i reg of
    Nothing -> vmPanic "receive: the current actor has no mailbox"
    Just b -> loop b
  where
    loop b = takeFirst b wants >>= maybe (takeMVar (abSig b) >> loop b) pure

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
      r <- takeFirst b wants
      case r of
        Just m -> pure (Right m)
        Nothing
          | dead -> pure (Left True)
          | otherwise -> do
              inTime <- waitUntil b deadline
              if inTime then loop b else pure (Left False)

-- park on the mailbox signal, for no longer than the time left; False: none is
waitUntil :: ABox -> Integer -> IO Bool
waitUntil b deadline = do
  now <- floor . (* 1e3) <$> getMonotonicTime
  if now >= deadline
    then pure False
    else True <$ timeout (fromInteger (min (deadline - now) 1000000) * 1000) (takeMVar (abSig b))

-- The answer to request `wanted`, which `holder` has, or whatever answer comes
-- next from it when `wanted` is 0 (runtime/actors_api.inc a_await). Its ordinary
-- messages stay queued. A holder that passed the request on says to whom, and that
-- actor is awaited from then on; an answer to another request is late, and dropped.
awaitAnswer :: ActorRuntime -> Integer -> Integer -> Integer -> Maybe Integer -> IO Value
awaitAnswer actors me first wanted deadline = do
  i <- ownMailbox actors me
  reg <- readIORef (arReg actors)
  maybe (vmPanic "await: the current actor has no mailbox") (loop first) (IM.lookup i reg)
  where
    loop holder b = do
      gone <- not . IM.member (fromIntegral holder) <$> readIORef (arReg actors)
      r <- modifyMVar (abQ b) $ \q ->
        pure $ case break (\(from, m) -> toInteger from == holder && isMarked m) q of
          (pre, (_, m) : post) -> (pre ++ post, Just m)
          _ -> (q, Nothing)
      case r of
        Just m@(VData _ 1 [VInt n, _]) | n == wanted || wanted == 0 -> pure (VData 3 0 [m])
        Just (VData _ 2 [VInt n, VInt next]) | n == wanted -> loop next b
        Just _ -> loop holder b
        Nothing
          | gone -> deadActor actors holder
          | Just at <- deadline -> do
              inTime <- waitUntil b at
              if inTime then loop holder b else pure (VData 3 1 [VStr "deadline"])
          | otherwise -> takeMVar (abSig b) >> loop holder b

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
    `S.union` S.fromList ["Handle.answer", "Handle.moved", "Handle.await", "Handle.dropLate", "Handle.claimMailbox"]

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
actorCallWith _ actors "Handle.claimMailbox" [_] = do
  i <- actorSelf actors
  boxes <- readIORef (arReg actors)
  case IM.lookup i boxes of
    Nothing -> pure (vBool False)
    Just b -> vBool <$> atomicModifyIORef' (abClaimed b) (\old -> (True, not old))
actorCallWith applyFn actors "spawn" [f] = do
  (i, b) <- newBox actors
  -- A spawned body receives its typed Self as an argument.
  writeIORef (abClaimed b) True
  mask $ \restore -> do
    start <- newEmptyMVar
    tid <- forkIO $ do
      t <- myThreadId
      -- Install cleanup before the first interruptible wait. A kill racing
      -- startup must always release waiters on abDone, even before entry.
      (do
          takeMVar start
          atomicModifyIORef' (arByTid actors) (\mm -> (M.insert t i mm, ()))
          restore $ do
            r <- try (applyFn f (VInt (fromIntegral i)))
            case r of
              Left e
                | Just ThreadKilled <- fromException e -> pure ()
                | otherwise -> do
                    endedBy actors i (panicText e)
                    diagnostic ("*** SOL PANIC [actor " ++ show i ++ "]: " ++ panicText e ++ " ***")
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
-- answers, under std/typedactor's calls and the prelude's `ask`
actorCallWith applyFn actors "Handle.answer" [to, n, v] = actorCallWith applyFn actors "send" [to, VData 4 1 [n, v]]
actorCallWith applyFn actors "Handle.moved" [to, n, next] = actorCallWith applyFn actors "send" [to, VData 4 2 [n, next]]
actorCallWith _ actors "Handle.await" [VData 9005 0 [VInt me], VInt holder, VInt n, VData 7 _ deadline] =
  awaitAnswer actors me holder n (case deadline of [VInt at] -> Just at; _ -> Nothing)
actorCallWith _ actors "Handle.dropLate" [VInt n] = do
  i <- actorSelf actors
  box <- IM.lookup i <$> readIORef (arReg actors)
  let late (_, m@(VData _ _ [VInt was, _])) = isMarked m && was < n
      late _ = False
  forM_ box $ \b -> modifyMVar_ (abQ b) (\q -> if any late q then pure (filter (not . late) q) else pure q)
  pure vUnit
-- sendFrozen: SHARE semantics; immutable values make sharing == sending.
actorCallWith applyFn actors "sendFrozen" [to, m] = actorCallWith applyFn actors "send" [to, m]
actorCallWith _ actors "receive" [VInt me] = actorTake actors me (const True)
actorCallWith _ actors "receiveFrom" [VInt me, VInt from] = actorTake actors me (== fromIntegral from)
-- Ok m, or Err "dead actor" (": why" unless it returned) once `from` has ended
-- with nothing from it queued
actorCallWith _ actors "receiveFromRes" [VInt me, VInt from] = do
  i <- ownMailbox actors me
  reg0 <- readIORef (arReg actors)
  case IM.lookup i reg0 of
    Nothing -> vmPanic "receiveFromRes: the current actor has no mailbox"
    Just b ->
      let loop = do
            gone <- not . IM.member (fromIntegral from) <$> readIORef (arReg actors)
            r <- takeFirst b (== fromIntegral from)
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
      r <- takeFirst b (== fromIntegral from)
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
      endedBy actors (fromIntegral i) "killed"
      atomicModifyIORef' (arReg actors) (\m -> (IM.delete (fromIntegral i) m, ()))
      case mt of
        Nothing -> pure ()
        Just tid -> killThread tid >> readMVar (abDone b)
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
actorCallWith _ _ "Sys.sleepUs" [VInt us] = threadDelay (nearInt us) >> pure vUnit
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
