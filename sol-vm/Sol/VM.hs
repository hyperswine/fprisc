{-# LANGUAGE LambdaCase #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- VM.hs — the Sol VM: dumb, mechanistic register interpreter.
--
--   * one frame of slots per activation (size known at compile time)
--   * fuel decremented at EVERY function entry — the same contract the
--     FPRISC compiler + actors.c use (function entry is the guaranteed
--     safepoint; structured control flow means recursion is the only loop).
--     No scheduler in this single-actor PoC: exhaustion refills and counts,
--     which is where a scheduler hook (or actor switch) slots in later.
--   * APPLY is fpr_apply's twin: PAP accumulation until saturation
--   * HCALL is the single trap into the Haskell HAL: prims, IO, and the
--     transactional file ops from Txn.hs
--   * no heap, no GC, no ARC at VM level: values are host values; the
--     real runtime's ARC discipline is enforced upstream by linearity

module Sol.VM
  ( module Sol.VM,
    module Sol.Val,
    module Sol.Hal,
    module Sol.VM.Actors,
    module Sol.VM.Vector,
  )
where

import qualified Control.Concurrent
import Control.Concurrent.MVar (putMVar)
import Sol.Parallel (parallelBudget, parallelLease)
import Control.Exception (finally, mask, onException)
import Control.Monad (foldM, unless, void, when)
import Data.Array ((!), bounds, listArray)
import qualified Data.Map.Lazy as ML
import Data.Array.IO (IOArray, newArray, readArray, writeArray)
import Data.IORef
import Data.Int (Int64)
import Data.List (foldl', minimumBy, sort)
import qualified Data.Map.Strict as M
import Data.Ord (comparing)
import qualified Data.Set as S
import GHC.Clock (getMonotonicTime)
import Sol.Bytecode
import Sol.Diagnostic
import qualified Sol.Format as Format
import qualified Sol.Gpu as Gpu
import Sol.Hal
import Sol.HandJIT
import Sol.Lang (Name)
import qualified Sol.Lang as Lang
import Sol.Mod
import qualified Sol.Process as Process
import qualified Sol.ScriptIO as ScriptIO
import Sol.Txn
import qualified Sol.VM.Debug as Debug
import Sol.VM.Actors
import Sol.VM.Vector
import Sol.Val
import Data.Unique (Unique, hashUnique, newUnique)
import Data.Bits (xor)
import qualified Data.ByteString as BS
import Data.Word (Word8)
import Sol.Web
import Sol.WebLive
import System.Environment (lookupEnv)
import System.Exit (exitSuccess)
import System.IO (hFlush, hPutStrLn, stderr, stdout)
import System.IO.Unsafe (unsafePerformIO)
import Compiler.Switch (envSwitch)

data VMEnv = VMEnv
  { vmBaseDir :: FilePath, -- the script's directory: module resolution root
    vmDataFile :: FilePath, -- <script>.soldata: the persistent msg log
    vmCons :: M.Map String (Int, Int), -- constructor name -> (tid, variant)
    vmShapes :: M.Map Int [String], -- record tid -> sorted field names (for JSON)
    vmProg :: BProg,
    vmCore :: Lang.Prog, -- Core, for the JIT front-end
    vmJit :: Maybe JitCtx, -- Nothing = JIT disabled, always interpret
    vmGpu :: Maybe Gpu.GpuCtx, -- Nothing = GPU tier off/unavailable
    vmTab :: Maybe (IORef (M.Map Name TabState)), -- Nothing = tabling off
    vmHal :: M.Map Name (Int, [Value] -> IO Value),
    vmFuel :: IORef Int,
    vmPreempts :: IORef Int,
    vmTx :: IORef TxState, -- the script transaction (run-overlap policy)
    vmActors :: ActorRuntime,
    vmDebug :: Maybe Debug.Debug
  }

fuelQuantum :: Int
fuelQuantum = 2000

-- fuel check at function entry: the compiler-inserted decrement's twin.
-- In the full runtime this is where the scheduler switches actors.
fuelTick :: VMEnv -> IO ()
fuelTick env = do
  f <- readIORef (vmFuel env)
  if f <= 1
    then do
      modifyIORef' (vmPreempts env) (+ 1)
      writeIORef (vmFuel env) fuelQuantum -- scheduler hook goes here
    else writeIORef (vmFuel env) (f - 1)

-- ---- auto-tabling (TablingModel.hs, made operational) ------------------
-- The model's gate, composed at the VM's dynamic dispatch:
--   compile-time eligibility (pure arithmetic Core, self-recursion ok)
--   -> probe (hash the int args) -> hit/miss -> LRU insert/evict.
-- Plus the runtime brake the model leaves to the caller: tabling is
-- enabled OPTIMISTICALLY on first entry (recursion must memoize its own
-- subcalls to win), then DROPPED post-hoc if the measured first call
-- came in under SOL_TABLE_MIN — "right conditions" means purity AND
-- observed cost, never enthusiasm.
data TabState = TIneligible | TOn !(IORef TabT)

data TabT = TabT
  { ttMap :: !(M.Map [Int64] (Value, Int)),
    ttTick :: !Int,
    ttHits :: !Int,
    ttMiss :: !Int,
    ttEvict :: !Int
  }

tabCap :: Int
tabCap = unsafePerformIO (maybe 4096 read <$> lookupEnv "SOL_TABLE_CAP")
{-# NOINLINE tabCap #-}

tabMinUs :: Double
tabMinUs = unsafePerformIO (maybe 500 read <$> lookupEnv "SOL_TABLE_MIN")
{-# NOINLINE tabMinUs #-}

-- pure-arithmetic eligibility over the fn's Core: the ONLY effects a
-- body in this fragment can have are heat.  Self-calls allowed (that is
-- the point); calls to anything else -> ineligible, conservatively.
tabEligible :: Lang.Prog -> Name -> Bool
tabEligible prog g = case M.lookup g prog of
  Just (ps, body) -> length ps <= 4 && ok (S.fromList ps) body
  Nothing -> False
  where
    -- ops from the ONE vocabulary (Bytecode.arithOps) + the pure helpers
    pureOps = S.fromList (M.keys arithOps ++ ["imod", "mod", "and2", "or2", "not"])
    ok locals c = case c of
      Lang.CInt _ -> True
      Lang.CVar v -> S.member v pureOps || v == g || S.member v locals
      Lang.CLet n a b -> ok locals a && ok (S.insert n locals) b
      Lang.CIf a b d -> ok locals a && ok locals b && ok locals d
      Lang.CTagEq _ _ a -> ok locals a
      Lang.CApp a b -> okHead locals (spineHead c) && ok locals a && ok locals b
      _ -> False
      where
        spineHead (Lang.CApp f _) = spineHead f
        spineHead x = x
        okHead bound (Lang.CVar v) = S.member v pureOps || v == g || S.member v bound
        okHead _ _ = False

dumpTabStats :: VMEnv -> IO ()
dumpTabStats env = case vmTab env of
  Nothing -> pure ()
  Just ref -> do
    m <- readIORef ref
    mapM_
      ( \(n, st) -> case st of
          TOn tref -> do
            t <- readIORef tref
            hPutStrLn stderr ("[table] " ++ n ++ ": " ++ show (ttHits t) ++ " hits / " ++ show (ttMiss t) ++ " misses / " ++ show (ttEvict t) ++ " evict (" ++ show (M.size (ttMap t)) ++ " cached)")
          TIneligible -> pure ()
      )
      (M.toList m)

-- a TAIL call into the table: a hit is served, a miss runs the callee
-- directly and is NOT stored.  Storing needs a continuation after the
-- callee returns, which is exactly what a tail call must not keep -- with
-- the ordinary probe a tail-recursive tabled function (count n acc) grew
-- the Haskell stack by one probe frame per iteration (2.4 GB at 3M).
-- The table still fills from the non-tail calls (fib's two recursive
-- calls are not tail), so memoization is unchanged where it matters.
execFnTail :: VMEnv -> Name -> [Value] -> IO Value
execFnTail env name args = case vmTab env of
  Nothing -> execFnRaw env name args
  Just ref -> do
    sts <- readIORef ref
    case M.lookup name sts of
      Just (TOn tref) | Just key <- mapM asI args -> do
        t <- readIORef tref
        case M.lookup key (ttMap t) of
          Just (v, _) -> do
            writeIORef tref t {ttHits = ttHits t + 1, ttTick = ttTick t + 1, ttMap = M.insert key (v, ttTick t) (ttMap t)}
            pure v
          Nothing -> execFnRaw env name args
      _ -> execFnRaw env name args
  where
    -- a larger Int has no key here: its low 64 bits are another number's
    asI (VInt i) | fitsI64Val i = Just (fromInteger i :: Int64)
    asI _ = Nothing

execFn :: VMEnv -> Name -> [Value] -> IO Value
execFn env name args = case vmTab env of
  Nothing -> execFnRaw env name args
  Just ref -> do
    sts <- readIORef ref
    case M.lookup name sts of
      Just TIneligible -> execFnRaw env name args
      Just (TOn tref) -> probe tref
      Nothing ->
        if tabEligible (vmCore env) name
          then do
            tref <- newIORef (TabT M.empty 0 0 0 0)
            modifyIORef' ref (M.insert name (TOn tref))
            t0 <- getMonotonicTime
            v <- execFn env name args -- reenter THROUGH the table: recursion memoizes
            t1 <- getMonotonicTime
            t <- readIORef tref
            -- post-hoc brake: drop the table when the first call was BOTH
            -- fast AND shallow.  A recursive call that generated many
            -- probes is already earning its table (the memoized time is
            -- not the counterfactual time); a cheap non-recursive helper
            -- is pure overhead — drop it and stop probing forever.
            when ((t1 - t0) * 1e6 < tabMinUs && ttHits t + ttMiss t < 8) $ do
              modifyIORef' ref (M.insert name TIneligible)
              verbose ("[table] " ++ name ++ ": dropped (first call " ++ show (round ((t1 - t0) * 1e6) :: Int) ++ "us, " ++ show (ttHits t + ttMiss t) ++ " probes — below SOL_TABLE_MIN)")
            pure v
          else do
            modifyIORef' ref (M.insert name TIneligible)
            execFnRaw env name args
  where
    probe tref
      | Just key <- mapM asI args = do
          t <- readIORef tref
          case M.lookup key (ttMap t) of
            Just (v, _) -> do
              writeIORef tref t {ttHits = ttHits t + 1, ttTick = ttTick t + 1, ttMap = M.insert key (v, ttTick t) (ttMap t)}
              pure v
            Nothing -> do
              v <- execFnRaw env name args
              t' <- readIORef tref
              let (m1, ev) =
                    if M.size (ttMap t') >= tabCap
                      then let lruK = fst (minimumBy (comparing (snd . snd)) (M.toList (ttMap t'))) in (M.delete lruK (ttMap t'), 1)
                      else (ttMap t', 0)
              writeIORef tref t' {ttMiss = ttMiss t' + 1, ttEvict = ttEvict t' + ev, ttTick = ttTick t' + 1, ttMap = M.insert key (v, ttTick t') m1}
              pure v
      | otherwise = execFnRaw env name args
    -- a larger Int has no key here: its low 64 bits are another number's
    asI (VInt i) | fitsI64Val i = Just (fromInteger i :: Int64)
    asI _ = Nothing

-- Specialization leaves tiny callbacks such as identity and flipped Cons.
-- Resolve one level of static forwarding once per call site. Only accept
-- instructions that read existing arguments. Keep instruction offsets,
-- argument evaluation, fuel and the target's tail dispatch unchanged.
-- Look up callees in the original program so forwarding cycles are finite.
linkCalls :: Lang.Prog -> BProg -> BProg
linkCalls core prog = ML.mapWithKey prepare prog
  where
    -- A non-tabled tail loop already knows its own code. Avoid symbol
    -- and table lookups on each back edge, including long generated names.
    prepare name fn = fn {fnCode = fmap resolve (fnCode fn)}
      where
        canLoop = not (tabEligible core name)
        resolve (TailCall target regs)
          | name == target, length regs == fnArity fn, canLoop = Recur regs
        resolve op = link op
    link original@(Call dst name args)
      | Just (Fn ar _ code) <- M.lookup name prog
      , ar == length args, bounds code == (0,0) =
          case code ! 0 of
            Ret 0 | [src] <- args -> ReturnArg dst src
            TailCall target regs
              | length regs == ar, sort regs == [0 .. ar - 1] ->
                  let sources = listArray (0, ar - 1) args
                  in ForwardCall dst target (map (sources !) regs)
            _ -> original
    link other = other

execFnRaw :: VMEnv -> Name -> [Value] -> IO Value
execFnRaw env name args = do
  fuelTick env
  case M.lookup name (vmProg env) of
    Nothing -> vmPanic ("no such function: " ++ name)
    Just fn -> enterFrame env name fn args

enterFrame :: VMEnv -> Name -> Fn -> [Value] -> IO Value
enterFrame env name fn args
  | length args /= fnArity fn = vmPanic ("call " ++ name ++ ": arity mismatch")
  | otherwise = do
      -- Each activation owns a dense frame, including reentrant calls and
      -- tail transfers. Nothing distinguishes an unwritten slot.
      frame <- newArray (0, fnSlots fn - 1) Nothing
      let load :: Reg -> [Value] -> IO ()
          load _ [] = pure ()
          load r (x:xs) = writeSlot frame r x >> load (r + 1) xs
      load 0 args
      ticket <- case vmDebug env of
        Nothing -> pure Nothing
        Just d -> Debug.enter d name args
      runLoop env ticket frame name fn 0

type Frame = IOArray Reg (Maybe Value)

-- Preserve the strictness of the original register map. Never leave a
-- delayed register computation holding on to its source frame.
writeSlot :: Frame -> Reg -> Value -> IO ()
writeSlot frame r v = v `seq` writeArray frame r (Just v)

runLoop :: VMEnv -> Maybe Debug.Ticket -> Frame -> Name -> Fn -> Int -> IO Value
runLoop env ticket frame name fn = go
  where
    fetch pc = fnCode fn ! pc
    rd :: Reg -> IO Value
    rd r = readArray frame r >>= \case
      Just v -> pure v
      Nothing -> vmPanic ("read of unwritten slot r" ++ show r)
    wr = writeSlot frame

    go pc = case fetch pc of
      LoadI r i -> wr r (VInt i) >> go (pc + 1)
      LoadS r s -> wr r (VStr s) >> go (pc + 1)
      Move d s -> rd s >>= wr d >> go (pc + 1)
      Arith2 op d a b -> do
        va <- rd a
        vb <- rd b
        wr d =<< arith op va vb
        go (pc + 1)
      Jmp l -> go l
      Jz r l ->
        rd r >>= \case
          VData t v _ | t == boolT -> if v == 0 then go l else go (pc + 1)
          other -> vmPanic ("JZ: non-bool " ++ show other)
      LabelI {} -> go (pc + 1)
      ReturnArg d src -> do
        v <- rd src
        fuelTick env
        wr d v
        go (pc + 1)
      ForwardCall d g as -> do
        vs <- mapM rd as
        fuelTick env
        wr d =<< execFnTail env g vs
        go (pc + 1)
      Call d g as -> do
        vs <- mapM rd as
        wr d =<< execFn env g vs
        go (pc + 1)
      Recur as -> do
        vs <- mapM rd as
        fuelTick env
        enterFrame env name fn vs
      TailCall g as -> do
        vs <- mapM rd as
        -- the last action of this activation: GHC compiles it as a jump,
        -- so nothing of this frame (the array, the continuation) survives
        execFnTail env g vs
      HCall d g as -> do
        vs <- mapM rd as
        wr d =<< halCall env g vs
        go (pc + 1)
      MkPap d g -> do
        ar <- arityOf env g
        wr d (VPap g [] ar)
        go (pc + 1)
      Apply d f a -> do
        vf <- rd f
        va <- rd a
        wr d =<< apply env vf va
        go (pc + 1)
      Mk d t v fs -> do
        vs <- mapM rd fs
        wr d (VData t v vs)
        go (pc + 1)
      TagEq d t v s ->
        rd s >>= \case
          VData t' v' _ -> wr d (vBool (t == t' && v == v')) >> go (pc + 1)
          _ -> wr d vFalse >> go (pc + 1)
      Proj d i s ->
        rd s >>= \case
          VData _ _ fs | i < length fs -> wr d (fs !! i) >> go (pc + 1)
          other -> vmPanic ("PROJ: bad value " ++ show other)
      Ret r -> case ticket of
        Nothing -> rd r
        Just t -> do
          v <- rd r
          Debug.returned t v
          pure v
      ErrI m -> vmPanic m

-- ---- deferred work (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, 12.4) ----
--
-- `Defer.run label f` does not call `f`. It queues it for the moment after
-- the statement commits and answers an opaque `Deferred a`. The statement
-- runner (Sol.Main.Tx) then runs the queue as immediate work, in order, and
-- settles the statement's result before a later statement can read it. A
-- statement that is re-run on a conflict starts a new attempt, so nothing an
-- abandoned attempt queued ever runs. A settled `Deferred a` is the plain
-- value; `Defer.value` reads it, and refuses one that is not settled.
data DeferCell = DeferPending String Value | DeferDone Value

type TraceBuffer = (Integer, [Value])

data DeferState = DeferState
  { dsOwner :: Maybe Unique, -- the attempt the cells belong to
    dsCells :: [(Int, DeferCell)], -- newest first
    dsRunning :: Bool, -- the queue is being run: nothing more may be queued
    dsNotes :: [String], -- this attempt's `Plan.record` labels, newest first
    dsTraces :: [(Integer, TraceBuffer)], -- attempt-local process events, newest first
    dsPlan :: [String] -- labels of committed statements, newest first
  }

{-# NOINLINE deferState #-}
deferState :: IORef DeferState
deferState = unsafePerformIO (newIORef (DeferState Nothing [] False [] [] []))

-- `sol --dry-run`: statements run, nothing is committed, deferred work is
-- listed and not run
{-# NOINLINE dryRunMode #-}
dryRunMode :: IORef Bool
dryRunMode = unsafePerformIO (newIORef False)

-- a new statement attempt: what an earlier attempt queued or noted is gone
deferBegin :: IO ()
deferBegin = do
  u <- newUnique
  atomicModifyIORef' deferState (\s -> (s {dsOwner = Just u, dsCells = [], dsTraces = [], dsRunning = False, dsNotes = []}, ()))

-- the labels of the work still queued, in order
deferPending :: IO [String]
deferPending = (\s -> reverse [l | (_, DeferPending l _) <- dsCells s]) <$> readIORef deferState

-- the statement committed: its notes join the run's plan
deferCommitNotes :: IO ()
deferCommitNotes = atomicModifyIORef' deferState (\s -> (s {dsPlan = dsNotes s ++ dsPlan s, dsNotes = []}, ()))

-- every `Plan.record` label of the statements committed so far, in order
planNotes :: IO [String]
planNotes = reverse . dsPlan <$> readIORef deferState

-- what `Plan.record` noted in the statements that completed
dryRunPlan :: IO ()
dryRunPlan = do
  notes <- planNotes
  unless (null notes) $ do
    putStrLn "[sol] planned, not run:"
    mapM_ (putStrLn . ("  " ++)) notes
  hFlush stdout

-- run the queue, oldest first (called after the commit, as immediate work)
runDeferred :: VMEnv -> IO ()
runDeferred env = do
  atomicModifyIORef' deferState (\s -> (s {dsRunning = True}, ()))
  queue <- (\s -> reverse [(i, l, f) | (i, DeferPending l f) <- dsCells s]) <$> readIORef deferState
  (`finally` atomicModifyIORef' deferState (\s -> (s {dsRunning = False}, ()))) $
    mapM_ (\(i, _, f) -> do
      v <- apply env f vUnit
      atomicModifyIORef' deferState (\s -> (s {dsCells = [(j, if j == i then DeferDone v else c) | (j, c) <- dsCells s]}, ()))) queue

-- a statement's result once its deferred work has run: every settled
-- `Deferred a` inside it becomes the plain value
settleDeferred :: Value -> IO Value
settleDeferred = \case
  VLater u i -> do
    s <- readIORef deferState
    case (dsOwner s == Just u, lookup i (dsCells s)) of
      (True, Just (DeferDone v)) -> settleDeferred v
      _ -> pure (VLater u i)
  VData t k fs -> VData t k <$> mapM settleDeferred fs
  v -> pure v

deferCall :: Name -> [Value] -> Maybe (IO Value)
deferCall g args = case (g, args) of
  ("Defer.run", [VStr label, f]) -> Just $ do
    r <- atomicModifyIORef' deferState $ \s -> case dsOwner s of
      Just u | not (dsRunning s) -> let i = length (dsCells s) in (s {dsCells = (i, DeferPending label f) : dsCells s}, Just (VLater u i))
      _ -> (s, Nothing)
    maybe (vmPanic ("Defer.run \"" ++ label ++ "\": deferred work cannot queue more deferred work")) pure r
  ("Defer.done", [v]) -> Just (pure v)
  ("Defer.value", [v]) -> Just $ case v of
    VLater u i -> do
      s <- readIORef deferState
      case (dsOwner s == Just u, lookup i (dsCells s)) of
        (True, Just (DeferDone x)) -> pure x
        (True, Just (DeferPending label _)) -> vmPanic ("Defer.value: \"" ++ label ++ "\" has not run: deferred work runs after its statement commits, so read its value in a later statement")
        _ -> do
          dry <- readIORef dryRunMode
          when dry $ do
            putStrLn "[sol --dry-run] stops here: this statement reads the result of deferred work, which a dry run does not run"
            dryRunPlan
            exitSuccess
          vmPanic "Defer.value: this deferred value belongs to an earlier statement and was not part of its result"
    VDeferred _ _ -> vmPanic "Defer.value: a deferred process result is read with Deferred.out, inside the plan that uses it"
    _ -> pure v
  -- Intent: nested handlers get independent tapes. Closing consumes the
  -- handle. A retry discards all open tapes along with the attempt's notes.
  ("Plan.openTrace", [_]) -> Just $ do
    i <- toInteger . hashUnique <$> newUnique
    atomicModifyIORef' deferState (\s -> (s {dsTraces = (i,(0,[])) : dsTraces s}, VInt i))
  ("Plan.noteTrace", [VInt i, event]) -> Just $ traceStep i $ \n xs ->
    ([(i, (n+1, event:xs))], VInt n)
  ("Plan.finishTrace", [VInt i]) -> Just $ traceStep i $ \_ xs ->
    ([], foldl' (\acc x -> VData listT 1 [x,acc]) (VData listT 0 []) xs)
  ("Plan.record", [VStr label, v]) -> Just (atomicModifyIORef' deferState (\s -> (s {dsNotes = label : dsNotes s}, ())) >> pure v)
  _ -> Nothing

traceStep :: Integer -> (Integer -> [Value] -> ([(Integer, TraceBuffer)], Value)) -> IO Value
traceStep i step = do
  result <- atomicModifyIORef' deferState $ \s ->
    case lookup i (dsTraces s) of
      Nothing -> (s, Nothing)
      Just (n, xs) -> let (entries, v) = step n xs
                       in (s {dsTraces = entries ++ filter ((/= i) . fst) (dsTraces s)}, Just v)
  maybe (vmPanic "closed or expired process trace") pure result

-- A stage's committed result, as the stage journal keeps it so that
-- `--resume` can skip the stage and still hand its value to later
-- statements. Only plain data is kept; a stage whose result holds a handle,
-- a function or a linear store is not marked done and runs again.
data JournalValue = JInt Integer | JNum Double | JStr String | JBytes [Word8] | JData Int Int [JournalValue]
  deriving (Show, Read)

toJournalValue :: Value -> Maybe JournalValue
toJournalValue = \case
  VInt k -> Just (JInt k)
  VNum d -> Just (JNum d)
  VStr t -> Just (JStr t)
  VBytes b -> Just (JBytes (BS.unpack b))
  VData tag arity vs -> JData tag arity <$> mapM toJournalValue vs
  _ -> Nothing

fromJournalValue :: JournalValue -> Value
fromJournalValue = \case
  JInt k -> VInt k
  JNum d -> VNum d
  JStr t -> VStr t
  JBytes ws -> VBytes (BS.pack ws)
  JData tag arity vs -> VData tag arity (map fromJournalValue vs)

-- ---- irreversible operations in a stage are journalled ----------------------
-- (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, 12.6 points 3 to 5)
--
-- `--resume` runs again a stage that did not finish. Inside a `>!` statement
-- that is a stage, each irreversible operation is therefore written to the
-- stage journal: "started" before it runs, "done" with its outcome after.
-- When the stage is resumed, an operation that is done answers its recorded
-- outcome and does not run. One that started and did not finish stops the
-- resume: it may or may not have happened, and the user decides.
--
-- The key is the operation, a hash of its arguments, and how many times that
-- pair has occurred in the stage, so two equal calls are two entries.
data OpJournal = OpJournal
  { ojStage :: Maybe (Int, String, FilePath), -- the statement, its stage label, the journal file
    ojKnown :: M.Map (Int, String) (Maybe (Maybe JournalValue)), -- from the earlier run: Nothing = started
    ojExpect :: [String], -- the earlier run's keys for this stage, in order, not yet met
    ojCount :: M.Map String Int,
    ojRedo :: S.Set String, -- `--redo KEY`
    ojInOnce :: Bool -- inside Stage.once: the whole function is one entry
  }

{-# NOINLINE opJournal #-}
opJournal :: IORef OpJournal
opJournal = unsafePerformIO (newIORef (OpJournal Nothing M.empty [] M.empty S.empty False))

-- what the earlier run wrote (`--resume`), and the keys to run again
opJournalLoad :: [(Int, String, Maybe (Maybe JournalValue))] -> [String] -> IO ()
opJournalLoad entries redo =
  atomicModifyIORef' opJournal (\s -> (s {ojKnown = M.fromList [((i, k), st) | (i, k, st) <- entries], ojRedo = S.fromList redo}, ()))

-- a statement starts: `Just` when it is a `>!` stage, with the keys the
-- earlier run recorded for it, in order
opJournalEnter :: Maybe (Int, String, FilePath) -> [String] -> IO ()
opJournalEnter stage expected =
  atomicModifyIORef' opJournal (\s -> (s {ojStage = stage, ojExpect = expected, ojCount = M.empty, ojInOnce = False}, ()))

opJournalLine :: Int -> String -> Maybe (Maybe JournalValue) -> String
opJournalLine i key st = "op:" ++ show (i, key, st) ++ "\n"

-- the primitives journalled by name; `write` and `read` are too when they
-- carry an immediate constructor (writeNow, appendNow, shNow)
journalNames :: S.Set Name
journalNames =
  S.fromList
    [ "Proc.runNow", "Proc.streamNow", "Proc.inheritNow", "Proc.pipeline", "Proc.runWith", "Proc.streamWith",
      "Proc.inheritWith", "Http.request", "Http.download", "Http.requestWith", "Http.downloadWith", "Fs.copyNow",
      "Fs.copyPublishNow", "Fs.removeNow", "Fs.renameNow", "Fs.copyWith", "Fs.removeWith", "Fs.renameWith", "NativeGit.push", "write", "read" ]

opJournalled :: VMEnv -> Name -> [Value] -> IO Value -> IO Value
opJournalled env g args act
  | not (S.member g journalNames) = act
  | otherwise = do
      s <- readIORef opJournal
      case (ojStage s, ojInOnce s, opName) of
        (Just _, False, Just name) | Just shown <- mapM keyText args -> journalRun (name ++ "#" ++ fnv (unwords shown)) (take 100 (unwords (name : map render args))) failed act
        _ -> act
  where
    con c = M.lookup c (vmCons env)
    opName = case (g, args) of
      ("write", [_, VData t v _]) | Just (t, v) == con "NowSet" -> Just "writeNow"
                                  | Just (t, v) == con "NowAdd" -> Just "appendNow"
      ("write", _) -> Nothing
      ("read", [VData t v _]) | Just (t, v) == con "NowSh" -> Just "shNow"
      ("read", _) -> Nothing
      _ -> Just g
    -- an outcome that says the operation failed: an `Err`, or a process
    -- that left with a code other than 0. A resumed stage tries it again.
    failed v = case v of
      VData t c _ | Just (t, c) == con "Err" -> True
      VData _ _ [VData t c (VInt code : _)] | Just (t, c) == con "ProcessResult" -> code /= 0
      VData _ _ [VData t c (VInt code : _)] | Just (t, c) == con "PipelineResult" -> code /= 0
      VData t c [VInt code]
        | Just (t, c) == con "Ok",
          g `elem` ["Proc.streamNow", "Proc.inheritNow", "Proc.streamWith", "Proc.inheritWith"] ->
            code /= 0
      VInt code | opName == Just "shNow" -> code /= 0
      _ -> False
    -- an argument the key can be made from: plain data, or a capability
    keyText v = case v of
      VCap _ -> Just (render v)
      _ -> show <$> toJournalValue v
    fnv :: String -> String
    fnv str = let h = foldl (\acc c -> ((acc `xor` fromIntegral (fromEnum c)) * 1099511628211) `mod` 18446744073709551616) (14695981039346656037 :: Integer) str
               in drop 1 (showHexPadded h)
    showHexPadded n = let d = "0123456789abcdef" in '#' : reverse (take 12 (go n ++ repeat '0'))
      where go 0 = []; go k = (d' !! fromIntegral (k `mod` 16)) : go (k `div` 16); d' = "0123456789abcdef"

stageOnce :: String -> IO Value -> IO Value
stageOnce label act = do
  s <- readIORef opJournal
  case (ojStage s, ojInOnce s) of
    (Just _, False) -> journalRun ("once:" ++ label) ("Stage.once \"" ++ label ++ "\"") (const False)
      ((atomicModifyIORef' opJournal (\st -> (st {ojInOnce = True}, ())) >> act) `finally` atomicModifyIORef' opJournal (\st -> (st {ojInOnce = False}, ())))
    _ -> act

-- run one journalled operation, or answer what the earlier run recorded
journalRun :: String -> String -> (Value -> Bool) -> IO Value -> IO Value
journalRun base shown failed act = do
  (stage, key, known, redo, mismatch) <- atomicModifyIORef' opJournal $ \s ->
    let n = M.findWithDefault 0 base (ojCount s) + 1
        key = base ++ "#" ++ show n
        (expect', mismatch) = case ojExpect s of
          [] -> ([], Nothing)
          k : rest | k == key -> (rest, Nothing)
                   | otherwise -> (k : rest, Just k)
        idx = maybe 0 (\(i, _, _) -> i) (ojStage s)
     in (s {ojCount = M.insert base n (ojCount s), ojExpect = expect'}, (ojStage s, key, M.lookup (idx, key) (ojKnown s), S.member key (ojRedo s), mismatch))
  case stage of
    Nothing -> act
    Just (idx, label, path) -> do
      let fresh = do
            appendFile path (opJournalLine idx key Nothing)
            -- a panic inside the operation is a failure too: only a run
            -- that was killed leaves the entry at "started"
            v <- act `onException` appendFile path (opJournalLine idx key (Just Nothing))
            appendFile path (opJournalLine idx key (Just (if failed v then Nothing else toJournalValue v)))
            pure v
      case (mismatch, known) of
        (Just wanted, _) -> vmPanic ("stage \"" ++ label ++ "\" did not replay the same way: the earlier run did " ++ wanted ++ " here, and this run asks for " ++ key ++ " (" ++ shown ++ "); run the script without --resume to start over")
        (_, Just (Just (Just jv))) | not redo -> do
          hPutStrLn stderr ("[sol --resume] stage \"" ++ label ++ "\": not repeated: " ++ shown)
          pure (fromJournalValue jv)
        (_, Just (Just Nothing)) | not redo -> do
          hPutStrLn stderr ("[sol --resume] stage \"" ++ label ++ "\": runs again, because it failed or its result could not be kept: " ++ shown)
          fresh
        (_, Just Nothing) | not redo ->
          vmPanic ("stage \"" ++ label ++ "\": " ++ shown ++ " started in the earlier run and did not finish, so it may or may not have happened. Run again with --resume --redo '" ++ key ++ "' to do it again, or without --resume to start over")
        _ -> fresh

arityOf :: VMEnv -> Name -> IO Int
arityOf env g = case M.lookup g (vmProg env) of
  Just fn -> pure (fnArity fn)
  Nothing -> case M.lookup g builtinArities of
    Just ar -> pure ar
    Nothing -> case M.lookup g (vmHal env) of
      Just (ar, _) -> pure ar
      Nothing
        | M.member g arithOps -> pure 2
        | otherwise -> vmPanic ("unknown symbol: " ++ g)

-- fpr_apply's twin: accumulate into a PAP; call at saturation
apply :: VMEnv -> Value -> Value -> IO Value
apply env (VPap g as 1) a = callSym env g (reverse (a : as))
apply _ (VPap g as n) a = pure (VPap g (a : as) (n - 1))
apply _ v _ = vmPanic ("APPLY: not a function: " ++ show v)

callSym :: VMEnv -> Name -> [Value] -> IO Value
callSym env g args
  | M.member g (vmProg env) = execFn env g args
  | g == "Script.replayable", [callback] <- args = txReplayableScope (vmTx env) (apply env callback vUnit)
  | Just act <- deferCall g args = act
  | g == "Stage.once", [VStr label, work] <- args = stageOnce label (apply env work vUnit)
  | g `elem` ["Stream.foldChunks", "Stream.foldLines", "Stream.foldCsv"] = streamFoldCall env g args
  | M.member g builtinArities = builtinCall env g args
  | Just op <- M.lookup g arithOps, [a, b] <- args = arith op a b
  | Just (_, f) <- M.lookup g (vmHal env) = opJournalled env g args (f args)
  | otherwise = vmPanic ("call to unknown symbol: " ++ g)

arith :: ArithOp -> Value -> Value -> IO Value
arith op (VInt a) (VInt b) = case op of
  OAdd -> pure (VInt (a + b))
  OSub -> pure (VInt (a - b))
  OMul -> pure (VInt (a * b))
  -- `div` (floored toward -infinity): matches v1.0 spec (D8) across native and Sol
  ODiv -> if b == 0 then vmPanic "division by zero" else pure (VInt (a `div` b))
  OLt -> pure (vBool (a < b))
  OLe -> pure (vBool (a <= b))
  OGt -> pure (vBool (a > b))
  OGe -> pure (vBool (a >= b))
  OEq -> pure (vBool (a == b))
  ONe -> pure (vBool (a /= b))
arith OEq a b = vBool <$> veqIO globalBst a b
arith ONe a b = fmap (vBool . not) (veqIO globalBst a b)
-- Numeric contagion: an inexact operand lifts the whole operation. Int/Int
-- stays quot (above); any VNum in the pair means true real arithmetic.
arith op (VNum a) (VNum b) = arithN op a b
arith op (VNum a) (VInt b) = arithN op a (intToDouble b)
arith op (VInt a) (VNum b) = arithN op (intToDouble a) b
arith op a b = vmPanic ("arith " ++ show op ++ ": bad operands " ++ show (a, b))

arithN :: ArithOp -> Double -> Double -> IO Value
arithN op a b = case op of
  OAdd -> pure (VNum (a + b))
  OSub -> pure (VNum (a - b))
  OMul -> pure (VNum (a * b))
  ODiv -> pure (VNum (a / b))
  OLt -> pure (vBool (a < b))
  OLe -> pure (vBool (a <= b))
  OGt -> pure (vBool (a > b))
  OGe -> pure (vBool (a >= b))
  OEq -> pure (vBool (a == b))
  ONe -> pure (vBool (a /= b))

halCall :: VMEnv -> Name -> [Value] -> IO Value
halCall env g args
  | g == "Script.replayable", [callback] <- args = txReplayableScope (vmTx env) (apply env callback vUnit)
  | Just act <- deferCall g args = act
  | g == "Stage.once", [VStr label, work] <- args = stageOnce label (apply env work vUnit)
  | g `elem` ["Stream.foldChunks", "Stream.foldLines", "Stream.foldCsv"] = streamFoldCall env g args
  | M.member g builtinArities = builtinCall env g args
  | otherwise = case M.lookup g (vmHal env) of
      Just (ar, f)
        | length args == ar -> opJournalled env g args (f args)
        | otherwise -> vmPanic ("HCALL " ++ g ++ ": arity mismatch")
      Nothing -> vmPanic ("HCALL: unknown HAL symbol " ++ g)

-- The host owns the iteration, so long scans do not retain one VM frame per
-- chunk/line. The callback controls what the accumulator retains.
streamFoldCall :: VMEnv -> Name -> [Value] -> IO Value
streamFoldCall env name args = case args of
  [step, initial, reader] | name == "Stream.foldChunks" -> foldWith step initial reader
    (\rt key -> fmap (fmap (fmap VBytes)) (ScriptIO.readChunk rt key))
  [step, initial, VInt limit, reader] | name == "Stream.foldLines" ->
    foldWith step initial reader (\rt key -> fmap (fmap (fmap VBytes))
      (ScriptIO.readLineBytes rt (if limit >= 1 && limit <= 16777216 then fromInteger limit else 0) key))
  [step, initial, VInt fields, VInt field, VInt record, reader] | name == "Stream.foldCsv" ->
    foldWith step initial reader (\rt key -> fmap (fmap (fmap strings))
      (Format.readCsv rt (hostBudget fields) (hostBudget field) (hostBudget record) key))
  _ -> vmPanic (name ++ ": invalid arguments")
  where
    strings = foldr (\s xs -> VData listT 1 [VStr s,xs]) (VData listT 0 [])
    hostBudget n = if n>=0 && n<=16777216 then fromInteger n else -1
    foldWith step initial reader action = do
      runtime <- txRuntime (vmTx env)
      key <- case reader of
        VByteReader owner k | owner == ScriptIO.identity runtime -> pure k
        _ -> vmPanic "fold expects an owned byte reader"
      let next = action runtime key
          result x = VData 4 0 [x, reader]
          loop state = do
            pending <- txPendingBrief (vmTx env)
            r <- if null pending then do
                   txMarkPivot (vmTx env)
                   txMarkExternal (vmTx env) name
                   next
                 else pure (Left (pendingOrderMsg name "" pending))
            case r of
              Left why -> pure (result (VData 3 1 [VStr why]))
              Right Nothing -> pure (result (VData 3 0 [state]))
              Right (Just value) -> do
                partial <- apply env step state
                state' <- apply env partial value
                state' `seq` loop state'
      loop initial

builtinArities :: M.Map Name Int
builtinArities =
  M.union schemeArities $
    M.fromList
      [ ("myself", 1), ("spawn", 1), ("send", 2), ("sendLinear", 2), ("sendFrozen", 2), ("receive", 1), ("receiveFrom", 2), ("receiveFromRes", 2), ("receiveFromNow", 2), ("receiveUntil", 2), ("receiveFromUntil", 3), ("Sys.nextId", 1), ("Sys.actorAccept", 2), ("Sys.actorAccepts", 1),
        ("spawnCap", 3), ("spawnCapOn", 4), ("spawnOn", 2), ("spawnHeap", 2), ("Sys.spawnApp", 1), ("timeNow", 1),
        ("Handle.toActor", 1), ("Handle.ofActor", 1), ("Handle.toSelf", 1), ("Handle.ofSelf", 1), ("Handle.toMe", 1), ("Handle.ofMe", 1), ("Handle.toAny", 1), ("Handle.ofAny", 1), ("Handle.toMailbox", 1), ("Handle.ofMailbox", 1), ("Handle.toReply", 1), ("Handle.ofReply", 1), ("Handle.message", 1),
        ("Handle.answer", 3), ("Handle.moved", 3), ("Handle.await", 4), ("Handle.dropLate", 1), ("Handle.claimMailbox", 1),
        ("kill", 1), ("yield", 1), ("drop", 1), ("keep", 1), ("device", 1), ("reg32", 2),
        ("heapUsed", 1),
        ("Sys.poolReset", 1), ("Sys.mtime", 1), ("Sys.uptimeMs", 1), ("Sys.sleepUs", 1), ("Sys.logAt", 2), ("Sys.memStats", 1), ("Sys.memInfo", 1), ("Sys.loop", 2),
        ("use", 1), ("run", 2), ("View.serve", 5), ("View.liveApp", 10),
        ("Pixel.tint", 3), ("SolPar.listRunGrain", 4), ("SolPar.vectorRunGrain", 4), ("SolPar.listRun", 3), ("SolPar.vectorRun", 3), ("Vector.Lin.new", 1), ("Vector.Lin.range", 2), ("Vector.Lin.mmul", 5), ("Vector.Lin.push", 2), ("Vector.Lin.len", 1), ("Vector.Lin.get", 2),
        ("Vector.Lin.set", 3), ("Vector.Lin.pack", 3), ("Vector.Lin.map", 2), ("Vector.Lin.filter", 2), ("Vector.Lin.fold", 3),
        ("Vector.Lin.toList", 1), ("Vector.Lin.fromList", 1), ("Vector.Lin.free", 1),
        ("Vector.Lin.dup", 1), ("Vector.Lin.Experimental.iota", 1),
        ("Vector.fromList", 1), ("Vector.toList", 1), ("Vector.len", 1), ("Vector.get", 2), ("Vector.set", 3), ("Vector.push", 2), ("Vector.map", 2), ("Vector.fold", 3), ("Vector.filter", 2), ("Vector.Lin.freeze", 1),
        ("Vector.Lin.Experimental.zipAdd", 2), ("Vector.Lin.Experimental.zipSub", 2), ("Vector.Lin.Experimental.zipMul", 2), ("Vector.Lin.Experimental.dot", 2), ("Vector.Lin.Experimental.scale", 2),
        ("sortListWith", 2),
        ("nodeGet", 2), ("nodeWith", 4), ("nodeSet", 3),
        ("mapLinStrings", 1), ("mapLinInts", 1), ("mapLinReserve", 2), ("mapLinInsert", 3), ("mapLinInsertWith", 4), ("mapLinSlot", 2), ("mapLinValueAt", 2), ("mapLinSetAt", 3), ("mapLinRemoveAt", 2), ("mapLinRemove", 2), ("mapLinSize", 1), ("mapLinCapacity", 1), ("mapLinFold", 3), ("mapLinToList", 1), ("mapLinFree", 1),
        ("fixedmapStrings", 1), ("fixedmapInts", 1), ("fixedmapInsert", 3), ("fixedmapInsertWith", 4), ("fixedmapCapacity", 1), ("fixedmapGrowable", 1), ("fixedmapSlot", 2), ("fixedmapValueAt", 2), ("fixedmapSetAt", 3), ("fixedmapRemoveAt", 2), ("fixedmapRemove", 2), ("fixedmapSize", 1), ("fixedmapFold", 3), ("fixedmapToList", 1), ("fixedmapFree", 1)
      ]

vecHooks :: VMEnv -> VecHooks
vecHooks env =
  VecHooks
    { vhApply = apply env,
      vhArith = arith,
      vhProg = vmProg env,
      vhCore = vmCore env,
      vhJit = vmJit env,
      vhGpu = vmGpu env,
      vhFuel = vmFuel env,
      vhPreempts = vmPreempts env,
      vhFuelQuantum = fuelQuantum
    }

builtinCall :: VMEnv -> Name -> [Value] -> IO Value
builtinCall env g args
  | M.member g schemeArities = schemeCallWith (vecHooks env) g args
  | g == "use" || g == "run" = modCall env g args
  | g == "View.serve" = viewServe env args
  | g == "View.liveApp" = viewLiveApp env args
  | g == "SolPar.vectorRun" || g == "SolPar.listRun" = parallelChunks env (VInt 128 : args)
  | g == "SolPar.vectorRunGrain" || g == "SolPar.listRunGrain" = parallelChunks env args
  | S.member g actorNames = actorCallWith (apply env) (vmActors env) g args
  | otherwise = vecCallWith (vecHooks env) g args

parallelChunks :: VMEnv -> [Value] -> IO Value
parallelChunks env [VInt grain, chunkFn, join, input] = do
  let caps = parallelBudget
      serial = apply env chunkFn input
  if caps <= 1 || grain <= 0 then serial else mask $ \restore -> do
    lease <- Control.Concurrent.tryTakeMVar parallelLease
    case lease of
      Nothing -> restore serial
      Just () -> restore (dispatch caps serial) `finally` putMVar parallelLease ()
  where
    dispatch caps serial = do
      (count, pieces) <- case input of
        VVec vec -> do
          n <- lenVec vec
          pure (n, \ranges -> [do v@(VVec dst) <- newVec
                                  mapM_ (\i -> getVec vec i >>= pushVec dst) [start..start+size-1]
                                  pure v | (start,size) <- ranges])
        _ -> do
          let unpack (VData t 1 [x,xs]) | t == listT = x : unpack xs
              unpack (VData t 0 []) | t == listT = []
              unpack _ = error "SolPar: malformed list"
              pack = foldr (\x xs -> VData listT 1 [x,xs]) (VData listT 0 [])
              split [] _ = []
              split ((_,size):rs) xs = let (prefix,suffix) = splitAt size xs
                                        in pure (pack prefix) : split rs suffix
              values = unpack input
          pure (length values, \rs -> split rs values)
      let lanes = min caps (fromInteger (toInteger count `div` grain))
      if lanes < 2 then serial else do
        active <- Control.Concurrent.getNumCapabilities
        when (active < lanes) (Control.Concurrent.setNumCapabilities lanes)
        let cuts = [i * count `div` lanes | i <- [0..lanes]]
            ranges = zipWith (\a b -> (a,b-a)) cuts (drop 1 cuts)
            worker piece = do
              fuel <- newIORef fuelQuantum
              preempts <- newIORef 0
              -- The JIT, GPU context and tabling caches have mutable state.
              let local = env { vmFuel = fuel, vmPreempts = preempts, vmJit = Nothing,
                                vmGpu = Nothing, vmTab = Nothing }
              piece >>= apply local chunkFn
        trace <- envSwitch False "SOL_PAR_TRACE"
        when trace $ hPutStrLn stderr ("[sol parallel] workers=" ++ show lanes)
        results <- Process.concurrentlyOnCapabilities (map worker (pieces ranges))
        case results of
          x:xs -> foldM (\a b -> apply env join a >>= \f -> apply env f b) x xs
          [] -> vmPanic "SolPar: empty group"
parallelChunks _ _ = vmPanic "SolPar: invalid arguments"

-- ---- gen_view: the MVU web behavior (Web.hs owns the transport) -------------
viewServe :: VMEnv -> [Value] -> IO Value
viewServe env [VInt port, fi, fu, fv, subsV] =
  serveWeb
    (fromIntegral port)
    (vmDataFile env)
    (vmShapes env)
    (vmCons env)
    [(fromIntegral ms, ev) | VData 4 0 [VInt ms, VStr ev] <- listItemsV subsV]
    Callbacks
      { cbInit = apply env fi,
        cbUpdate = \msg mdl -> apply env fu msg >>= \p -> apply env p mdl,
        cbView = apply env fv
      }
viewServe _ _ = vmPanic "View.serve: expected port init update view subs"

-- A Live app (sol/lib/live.sol builds the arguments, Sol.WebLive owns the
-- sockets and threads). Every thread of the server gets an environment of its
-- own: the JIT, GPU and tabling caches have mutable state.
viewLiveApp :: VMEnv -> [Value] -> IO Value
viewLiveApp env [VStr address, VInt port, state, effects, fready, fpage, finput, fstep, fframe, fsubs] = do
  wanted <- mapM effect (listItemsV effects)
  serveLiveApp address (fromIntegral port) state wanted app
  pure vUnit
  where
    app = do
      fuel <- newIORef fuelQuantum
      preempts <- newIORef 0
      let call = foldM (apply env { vmFuel = fuel, vmPreempts = preempts, vmJit = Nothing, vmGpu = Nothing, vmTab = Nothing })
          num = VInt . fromIntegral
      pure LiveApp
        { liveReady = \bound -> void (call fready [num bound]),
          livePage = \sid target st -> call fpage [num sid, VStr target, st] >>= \case
            VData _ _ [VInt status, VStr mime, VStr body] -> pure (fromIntegral status, mime, body)
            v -> bad "page" v,
          liveInput = \kind n text -> call finput [num kind, num n, VStr text],
          liveStep = \event st -> call fstep [event, st] >>= \case
            VData _ _ [after, asked] -> (,) after <$> mapM effect (listItemsV asked)
            v -> bad "step" v,
          liveFrame = \sid shown st -> call fframe [num sid, listV shown, st] >>= \case
            VData _ _ [frames, now] -> pure ([t | VStr t <- listItemsV frames], now)
            v -> bad "frame" v,
          liveSubs = \st -> (\v -> [(fromIntegral ms, name) | VData _ _ [VInt ms, VStr name] <- listItemsV v]) <$> call fsubs [st],
          liveEvent = \work -> call work [vUnit]
        }
    listV = foldr (\x xs -> VData listT 1 [x, xs]) (VData listT 0 [])
    effect = \case
      VData _ _ [VInt 0, VInt n, VStr text, _] -> pure (Send (fromIntegral n) text)
      VData _ _ [VInt 1, VInt ms, _, work] -> pure (Later (fromIntegral ms) work)
      VData _ _ [VInt 2, _, _, _] -> pure Stop
      v -> bad "an effect" v
    bad what v = vmPanic ("View.liveApp: " ++ what ++ " answered " ++ render v)
viewLiveApp _ _ = vmPanic "View.liveApp: expected address port state effects ready page input step frame subs"

-- ---- content-addressed file modules (Mod.hs does the work) -----------------
modCall :: VMEnv -> Name -> [Value] -> IO Value
modCall env "use" [VStr spec] = do
  r <- resolveModule ".sol" (vmBaseDir env) spec
  case r of
    Left e -> vmPanic e
    Right (p, h, (pinned, pin)) -> do
      unless pinned $
        verbose ("[sol] use: " ++ spec ++ " resolves to " ++ spec ++ "#b3:" ++ pin ++ " (pin this)")
      pure (VMod p h)
modCall _ "use" [v] = vmPanic ("use: expected a module spec string, got " ++ render v)
modCall env "run" [VMod p h, x] = do
  txMarkExternal (vmTx env) "run child module"
  policy <- txRetryPolicy <$> readIORef (vmTx env)
  r <- runModule policy p h (render x)
  case r of
    Left e -> vmPanic e
    Right (out, cpaths) -> do
      -- the read-before-run shape can NEVER commit: the child's write
      -- invalidates our snapshot, the retry re-runs the child, forever
      -- (amplifying its effects). Refuse deterministically instead.
      overlap <- txChildOverlap (vmTx env) cpaths
      if null overlap
        then pure (VStr out)
        else
          vmPanic
            ( "run: the child module committed to " ++ show overlap
                ++ ", which this transaction already read, listed, or wrote —"
                ++ " that can never validate (every retry re-runs the child)."
                ++ " Read those paths AFTER run, or pass data via stdin/stdout"
            )
modCall _ "run" [v, _] = vmPanic ("run: not a module: " ++ render v)
modCall _ g _ = vmPanic (g ++ ": bad arguments")
