{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE TupleSections #-}

-- Sol/HandJIT.hs -- THE native JIT tier of the Sol VM: hand-rolled,
-- no LLVM, two ISAs.
--
--   Sol.JitCore -> Sol.JitSSA -> Codegen.IR -> Codegen.SolJit -> hj_alloc
--
-- What gets compiled (unchanged from the LLVM tier it replaces):
-- RECURSION SCHEMES ONLY -- list map / filter / foldl and the Vec duals
-- vecmap / vecfilter / vecfold / vecmapr -- whose element function is a
-- top-level supercombinator in the pure arithmetic fragment, closed
-- over other such functions (recursion allowed, fuel-counted), with
-- captured scalars as typed extras and SoA columns as typed loads.
-- Everything else is the interpreter's job, by a decline that is
-- printed under SOL_JIT_DEBUG=1.
--
-- Integer division rounds down. An Int past 64 bits, a zero divisor and an
-- `error` each stop the kernel via the shared fuel protocol, and the loop
-- runs again in the interpreter for its exact answer or its own panic.
--
-- Cross-checking the OTHER ISA from this host: SOL_HJIT_XCHECK=<dir>
-- makes every install also assemble the A64 (or x86-64) blob and every
-- native run dump its inputs + outputs as a case file; tools/hjrun.c
-- (under qemu-user) executes the foreign blob on those inputs and
-- compares. The sol-native CI job drives the ARM64 replay.
module Sol.HandJIT
  ( JitCtx, initJIT, withBinderSigs, jitDebug, reportJitStats,
    jitAddConvertNs, jitAddKernelNs, jitIncDecline, jitIncOverflow, jitStatsOn,
    compileScheme, compileVecScheme, compileVecMapR,
    runMapFilter, runListScheme, runFold, runScalarMap, runVecMapFilter, runVecFold, runVecMapR,
    module Sol.JitCore,
  ) where

import qualified Codegen.Dump as IRDump
import qualified Codegen.IR as IR
import Codegen.Simplify (simplifySolProgram)
import Codegen.SolJit (SolTarget (..), assembleSolProgram)
import Sol.Diagnostic (diagnostic, verbose)
import System.IO (hPutStr, hPutStrLn, stderr)
import Control.Monad (forM_, when)
import Data.IORef
import Data.Int (Int64)
import qualified Data.Map.Strict as M
import Data.Word (Word64, Word8)
import Foreign.Marshal.Array (allocaArray, peekArray, withArray, withArrayLen)
import Foreign.Storable (peek, poke)
import qualified Sol.Metal as Metal
import qualified Sol.Parallel as Par
import Foreign.Ptr
import GHC.Clock (getMonotonicTimeNSec)
import Sol.JitCore
import Sol.JitSSA (buildListProgram, buildVecMapRProgram, buildVecProgram)
import Sol.Lang (Name, Prog)
import System.Environment (lookupEnv)
import System.IO (IOMode (..), hPutBuf, withBinaryFile)
import System.IO.Unsafe (unsafePerformIO)
import System.Info (arch)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Text.Printf (printf)
import Compiler.Switch (envSwitch)

foreign import ccall unsafe "hj_alloc" c_hjAlloc :: Ptr Word8 -> Int -> IO (Ptr Word8)

foreign import ccall unsafe "hj_has_sse41" c_hjHasSse41 :: IO Int

data Arch = X64 | A64 deriving (Eq, Show)

data JitStats = JitStats
  { jsCompiles :: !Int,
    jsCalls :: !Int,
    jsDeclines :: !Int,
    jsOverflows :: !Int,
    jsCompileNs :: !Word64,
    jsConvertNs :: !Word64,
    jsKernelNs :: !Word64
  }

emptyStats :: JitStats
emptyStats = JitStats 0 0 0 0 0 0 0

data JitCtx = JitCtx
  { jcArch :: Arch,
    jcSigs :: BinderSigs,
    jcParallel :: Par.Maps,
    jcMetal :: Metal.Maps,
    jcCache :: IORef (M.Map (String, Name) (Int64, JTy, JTy)),
    jcMapR :: IORef (M.Map (String, Name) (Int64, Int, [JTy])),
    jcCount :: IORef Int,
    jcXcheck :: Maybe FilePath,
    jcRun :: String, -- per-process tag so cross-check dumps from concurrent runs never collide
    jcStatsOn :: Bool,
    jcStats :: IORef JitStats
  }

jitStatsOn :: JitCtx -> Bool
jitStatsOn = jcStatsOn

jitAddCompileNs :: JitCtx -> Word64 -> IO ()
jitAddCompileNs jc dt = when (jcStatsOn jc) $ modifyIORef' (jcStats jc) $ \s -> s {jsCompiles = jsCompiles s + 1, jsCompileNs = jsCompileNs s + dt}

jitAddConvertNs :: JitCtx -> Word64 -> IO ()
jitAddConvertNs jc dt = when (jcStatsOn jc) $ modifyIORef' (jcStats jc) $ \s -> s {jsConvertNs = jsConvertNs s + dt}

jitAddKernelNs :: JitCtx -> Word64 -> IO ()
jitAddKernelNs jc dt = when (jcStatsOn jc) $ modifyIORef' (jcStats jc) $ \s -> s {jsCalls = jsCalls s + 1, jsKernelNs = jsKernelNs s + dt}

jitIncDecline :: JitCtx -> IO ()
jitIncDecline jc = when (jcStatsOn jc) $ modifyIORef' (jcStats jc) $ \s -> s {jsDeclines = jsDeclines s + 1}

jitIncOverflow :: JitCtx -> IO ()
jitIncOverflow jc = when (jcStatsOn jc) $ modifyIORef' (jcStats jc) $ \s -> s {jsOverflows = jsOverflows s + 1}

reportJitStats :: Maybe JitCtx -> IO ()
reportJitStats Nothing = do
  on <- envSwitch False "SOL_JIT_STATS"
  when on $ hPutStrLn stderr "[sol jit-stats] compiles=0 calls=0 declines=0 overflows=0 compile_ms=0.000 convert_ms=0.000 kernel_ms=0.000"
reportJitStats (Just jc) = when (jcStatsOn jc) $ do
  s <- readIORef (jcStats jc)
  hPutStrLn stderr (printf "[sol jit-stats] compiles=%d calls=%d declines=%d overflows=%d compile_ms=%.3f convert_ms=%.3f kernel_ms=%.3f" (jsCompiles s) (jsCalls s) (jsDeclines s) (jsOverflows s) (fromIntegral (jsCompileNs s) / 1e6 :: Double) (fromIntegral (jsConvertNs s) / 1e6 :: Double) (fromIntegral (jsKernelNs s) / 1e6 :: Double))

jitDebug :: String -> IO ()
jitDebug msg = do
  d <- envSwitch False "SOL_JIT_DEBUG"
  when d (diagnostic msg)

-- A new prepared program can reuse a binder name with different evidence
-- or a different body. Share counters, never compiled addresses, across it.
withBinderSigs :: BinderSigs -> JitCtx -> IO JitCtx
withBinderSigs sigs jc = do
  cache <- newIORef M.empty
  records <- newIORef M.empty
  jitDebug ("[jit-debug] checked binders=" ++ show (M.size sigs))
  maps <- Metal.newMaps
  par <- Par.newMaps
  pure jc {jcParallel = par, jcMetal = maps, jcSigs = sigs, jcCache = cache, jcMapR = records}

initJIT :: IO (Maybe JitCtx)
initJIT = do
  x <- lookupEnv "SOL_HJIT_XCHECK"
  statsOn <- envSwitch False "SOL_JIT_STATS"
  t <- getPOSIXTime
  let run = "r" ++ show (floor (t * 1000000) `mod` (1000000000 :: Integer))
      mk a = Just <$> (JitCtx a M.empty <$> Par.newMaps <*> Metal.newMaps <*> newIORef M.empty <*> newIORef M.empty <*> newIORef 0 <*> pure x <*> pure run <*> pure statsOn <*> newIORef emptyStats)
  case arch of
    "x86_64" -> do
      ok <- c_hjHasSse41
      if ok /= 0
        then mk X64
        else verbose "[jit] x86-64 without SSE4.1 (roundsd): native tier disabled, interpreting" >> pure Nothing
    "aarch64" -> mk A64
    other -> verbose ("[jit] no native backend for " ++ other ++ ": interpreting") >> pure Nothing

-- ---- install: assemble, map executable, remember the symbol ----------------

-- address -> (symbol, nCols) for the cross-check dumps
symTable :: IORef (M.Map Int64 (String, Int))
symTable = unsafePerformIO (newIORef M.empty)
{-# NOINLINE symTable #-}

solTargetFor :: Arch -> SolTarget
solTargetFor X64 = SolX64
solTargetFor A64 = SolA64

archName :: Arch -> String
archName X64 = "x86-64"
archName A64 = "a64"

otherArch :: Arch -> Arch
otherArch X64 = A64
otherArch A64 = X64

cachePrefix :: JitCtx -> String
cachePrefix jc =
  "SolJitIR:v" ++ show IR.irVersion
    ++ ":"
    ++ archName (jcArch jc)
    ++ "|"

installSSA :: JitCtx -> String -> Int -> IR.Program -> IO (Maybe Int64)
installSSA jc sym nCols prog0 =
  case simplifySolProgram prog0 of
    Left err -> jitDebug ("[jit-debug] SSA simplify failed: " ++ err) >> pure Nothing
    Right (optProg, _) -> do
      dump <- lookupEnv "SOL_HJIT_DUMP"
      when (dump == Just "1") (hPutStr stderr (concatMap IRDump.dumpFn (M.elems optProg)))
      case assembleSolProgram (solTargetFor (jcArch jc)) sym optProg of
        Left err -> jitDebug ("[jit-debug] SSA codegen failed: " ++ err) >> pure Nothing
        Right bytes -> do
          let otherBytes = either (const []) id (assembleSolProgram (solTargetFor (otherArch (jcArch jc))) sym optProg)
          installBytes jc sym nCols bytes otherBytes

installBytes :: JitCtx -> String -> Int -> [Word8] -> [Word8] -> IO (Maybe Int64)
installBytes jc sym nCols bytes otherBytes = do
  p <- withArray bytes $ \pb -> c_hjAlloc pb (length bytes)
  let a = fromIntegral (ptrToIntPtr p)
  if a == 0
    then pure Nothing
    else do
      modifyIORef' symTable (M.insert a (sym, nCols))
      forM_ (jcXcheck jc) $ \dir -> do
        let other = otherArch (jcArch jc)
        writeWords (dir ++ "/" ++ sym ++ "." ++ archName other ++ ".bin") otherBytes
        writeWords (dir ++ "/" ++ sym ++ "." ++ archName (jcArch jc) ++ ".bin") bytes
      pure (Just a)
  where
    writeWords path bs = withBinaryFile path WriteMode $ \h -> withArrayLen bs $ \n pb -> hPutBuf h pb n

freshSym :: JitCtx -> IO String
freshSym jc = do
  k <- atomicModifyIORef' (jcCount jc) (\c -> (c + 1, c))
  pure (jcRun jc ++ "_t" ++ show k)

-- ---- the list tier: map / filter / foldl over unboxed lists ----------------

compileScheme :: JitCtx -> Prog -> String -> Name -> JTy -> JTy -> IO (Maybe (Int64, JTy, JTy))
compileScheme jc prog scheme root elemTy accTy0 = do
  let ckey = (cachePrefix jc ++ scheme ++ "|" ++ [tyChar elemTy] ++ "|" ++ [tyChar accTy0], root)
  cache <- readIORef (jcCache jc)
  case M.lookup ckey cache of
    Just hit -> pure (Just hit)
    Nothing -> do
      sym <- freshSym jc
      t0 <- if jcStatsOn jc then getMonotonicTimeNSec else pure 0
      case buildListProgram (jcSigs jc) sym prog scheme root elemTy accTy0 of
        Left err -> jitDebug ("[jit-debug] " ++ err) >> pure Nothing
        Right (_, irProg, accTy, retTy) ->
          installSSA jc sym 0 irProg >>= \case
            Nothing -> pure Nothing
            Just addr -> do
              when (scheme == "map") $ Par.register (jcParallel jc) addr 0 sym irProg
              when (jcStatsOn jc) $ getMonotonicTimeNSec >>= \t1 -> jitAddCompileNs jc (t1 - t0)
              verbose ("[jit] compiled " ++ scheme ++ "<" ++ root ++ "> elem=" ++ [tyChar elemTy] ++ (if scheme == "foldl" then " acc=" ++ [tyChar accTy] else "") ++ " (shared SSA " ++ archName (jcArch jc) ++ ")")
              atomicModifyIORef' (jcCache jc) (\m -> (M.insert ckey (addr, accTy, retTy) m, ()))
              pure (Just (addr, accTy, retTy))

-- ---- the Vec tier: typed duals over SoA columns ----------------------------

compileVecScheme :: JitCtx -> Prog -> String -> Name -> Bool -> [JTy] -> String -> [JTy] -> JTy -> IO (Maybe (Int64, JTy, JTy))
compileVecScheme jc prog scheme root scalar colTys laySig exTys accTy0 = do
  let ckey = (cachePrefix jc ++ scheme ++ "|" ++ laySig ++ "|" ++ map tyChar exTys ++ "|" ++ [tyChar accTy0], root)
  cache <- readIORef (jcCache jc)
  case M.lookup ckey cache of
    Just hit -> pure (Just hit)
    Nothing -> do
      sym <- freshSym jc
      t0 <- if jcStatsOn jc then getMonotonicTimeNSec else pure 0
      case buildVecProgram (jcSigs jc) sym prog scheme root scalar colTys exTys accTy0 of
        Left err -> jitDebug ("[jit-debug] " ++ err) >> pure Nothing
        Right (_, irProg, accTy, retTy) ->
          installSSA jc sym (length colTys) irProg >>= \case
            Nothing -> pure Nothing
            Just addr -> do
              when (scheme == "vecmap" && not (null colTys)) $ Par.register (jcParallel jc) addr (length colTys) sym irProg
              when (scheme == "vecmap" && scalar && colTys == [JI] && retTy == JI && all (== JI) exTys) $
                forM_ (M.lookup (sym ++ "_f") irProg) (Metal.registerMap (jcMetal jc) addr)
              when (jcStatsOn jc) $ getMonotonicTimeNSec >>= \t1 -> jitAddCompileNs jc (t1 - t0)
              verbose ("[jit] compiled " ++ scheme ++ "<" ++ root ++ "> over SoA layout " ++ laySig ++ (if not (null exTys) then " + " ++ show (length exTys) ++ " captured scalar(s)" else "") ++ " (shared SSA " ++ archName (jcArch jc) ++ ")")
              atomicModifyIORef' (jcCache jc) (\m -> (M.insert ckey (addr, accTy, retTy) m, ()))
              pure (Just (addr, accTy, retTy))

-- record-returning map: one typed dual per field, native SoA construction
compileVecMapR :: JitCtx -> Prog -> Name -> Bool -> [JTy] -> String -> [JTy] -> IO (Maybe (Int64, Int, [JTy]))
compileVecMapR jc prog root scalar colTys laySig exTys = do
  let ckey = (cachePrefix jc ++ "vecmapr|" ++ laySig ++ "|" ++ map tyChar exTys, root)
  cache <- readIORef (jcMapR jc)
  case M.lookup ckey cache of
    Just hit -> pure (Just hit)
    Nothing -> do
      sym <- freshSym jc
      t0 <- if jcStatsOn jc then getMonotonicTimeNSec else pure 0
      case buildVecMapRProgram (jcSigs jc) sym prog root scalar colTys exTys of
        Left err -> jitDebug ("[jit-debug] " ++ err) >> pure Nothing
        Right (_, irProg, tid, ftys) ->
          installSSA jc sym (length colTys) irProg >>= \case
            Nothing -> pure Nothing
            Just addr -> do
              when (jcStatsOn jc) $ getMonotonicTimeNSec >>= \t1 -> jitAddCompileNs jc (t1 - t0)
              verbose ("[jit] compiled vecmapr<" ++ root ++ "> " ++ show (length ftys) ++ " field dual(s) over " ++ laySig ++ (if not (null exTys) then " + " ++ show (length exTys) ++ " captured scalar(s)" else "") ++ " (shared SSA " ++ archName (jcArch jc) ++ ")")
              let hit = (addr, tid, ftys)
              atomicModifyIORef' (jcMapR jc) (\m -> (M.insert ckey hit m, ()))
              pure (Just hit)

-- ---- native invocation (fuel cell reconciled by the VM) --------------------
--   list map/filter: i64 drv(fuel*, in*, n, out*)      fold: (fuel*, in*, n, acc0)
--   vec  map/filter: i64 drv(fuel*, extras*, cols**, n, out*)  fold: (..., n, acc0)
--   vecmapr:         i64 drv(fuel*, extras*, cols**, n, outs**)

type Drv4 = Ptr Int64 -> Ptr Int64 -> Int64 -> Ptr Int64 -> IO Int64

type DrvF = Ptr Int64 -> Ptr Int64 -> Int64 -> Int64 -> IO Int64

type Drv5 = Ptr Int64 -> Ptr Int64 -> Ptr Int64 -> Int64 -> Ptr Int64 -> IO Int64

type DrvF5 = Ptr Int64 -> Ptr Int64 -> Ptr Int64 -> Int64 -> Int64 -> IO Int64

foreign import ccall "dynamic" mkDrv4 :: FunPtr Drv4 -> Drv4

foreign import ccall "dynamic" mkDrvF :: FunPtr DrvF -> DrvF

foreign import ccall "dynamic" mkDrv5 :: FunPtr Drv5 -> Drv5

foreign import ccall "dynamic" mkDrvF5 :: FunPtr DrvF5 -> DrvF5

fp :: Int64 -> FunPtr a
fp addr = castPtrToFunPtr (intPtrToPtr (fromIntegral addr))

runMapFilter :: Int64 -> Ptr Int64 -> [Int64] -> IO (Int64, [Int64])
runMapFilter = runListScheme Nothing

runListScheme :: Maybe JitCtx -> Int64 -> Ptr Int64 -> [Int64] -> IO (Int64, [Int64])
runListScheme context addr pfuel xs =
  withArrayLen xs $ \n pin ->
    allocaArray (max 1 n) $ \pout -> do
      initial <- captureFuel pfuel
      let serial = mkDrv4 (fp addr) pfuel pin (fromIntegral n) pout
      k <- case (initial,context) of
        (Nothing,Just jc) -> Par.dispatch (jcParallel jc) addr pfuel nullPtr pin pout n serial
        _ -> serial
      out <- peekArray (fromIntegral k) pout
      xcheck initial pfuel addr 0 [] [xs] (fromIntegral n) 0 (k : out)
      pure (k, out)

runFold :: Int64 -> Ptr Int64 -> Int64 -> [Int64] -> IO Int64
runFold addr pfuel acc0 xs =
  withArrayLen xs $ \n pin -> do
    initial <- captureFuel pfuel
    r <- mkDrvF (fp addr) pfuel pin (fromIntegral n) acc0
    xcheck initial pfuel addr 1 [] [xs] (fromIntegral n) acc0 [r]
    pure r

-- Both backends fill a fresh VM column directly. Only CPU execution may
-- poison the fuel cell. Cross-ISA dumps always describe the native SSA code.
runScalarMap :: JitCtx -> Bool -> Int64 -> Ptr Int64 -> [Int64] -> Ptr (Ptr Int64) -> Int -> Ptr Int64 -> IO ()
runScalarMap jc gpu addr pfuel extras cols n out = do
  initial <- captureFuel pfuel
  let cpu = withArray (extras ++ [0]) $ \pex -> do
        let serial = mkDrv5 (fp addr) pfuel pex (castPtr cols) (fromIntegral n) out
        _ <- case initial of
          Just _ -> serial
          Nothing -> Par.dispatch (jcParallel jc) addr pfuel pex (castPtr cols) out n serial
        pure ()
  case initial of
    Just _ -> do
      cpu
      inputs <- colsFor addr cols n
      results <- peekArray n out
      xcheck initial pfuel addr 2 extras inputs (fromIntegral n) 0 (fromIntegral n : results)
    Nothing | gpu -> do
      used <- Metal.dispatch (jcMetal jc) addr cols out n extras cpu
      when used $ do
        fuel <- peek pfuel
        poke pfuel (fuel - fromIntegral n)
    Nothing -> cpu

runVecMapFilter :: Int64 -> Ptr Int64 -> [Int64] -> Ptr (Ptr Int64) -> Int -> IO (Int64, [Int64])
runVecMapFilter addr pfuel extras cols n =
  withArrayLen (extras ++ [0]) $ \_ pex ->
    allocaArray (max 1 n) $ \pout -> do
      initial <- captureFuel pfuel
      k <- mkDrv5 (fp addr) pfuel pex (castPtr cols) (fromIntegral n) pout
      out <- peekArray (fromIntegral k) pout
      colsIn <- colsFor addr cols n
      xcheck initial pfuel addr 2 extras colsIn (fromIntegral n) 0 (k : out)
      pure (k, out)

runVecFold :: Int64 -> Ptr Int64 -> [Int64] -> Ptr (Ptr Int64) -> Int -> Int64 -> IO Int64
runVecFold addr pfuel extras cols n acc0 =
  withArrayLen (extras ++ [0]) $ \_ pex -> do
    initial <- captureFuel pfuel
    r <- mkDrvF5 (fp addr) pfuel pex (castPtr cols) (fromIntegral n) acc0
    colsIn <- colsFor addr cols n
    xcheck initial pfuel addr 3 extras colsIn (fromIntegral n) acc0 [r]
    pure r

runVecMapR :: Int64 -> Ptr Int64 -> [Int64] -> Ptr (Ptr Int64) -> Int -> [Ptr Int64] -> IO ()
runVecMapR addr pfuel extras cols n outs =
  withArrayLen (extras ++ [0]) $ \_ pex ->
    withArray outs $ \pouts -> do
      initial <- captureFuel pfuel
      _ <- mkDrv5 (fp addr) pfuel pex (castPtr cols) (fromIntegral n) (castPtr pouts)
      colsIn <- colsFor addr cols n
      outVals <- if initial == Nothing then pure [] else mapM (peekArray n) outs
      xcheck initial pfuel addr 4 extras colsIn (fromIntegral n) 0 (fromIntegral (length outs) : concat outVals)

-- ---- cross-check dumps ---------------------------------------------------------
-- case file, little-endian i64 words:
--   [magic 0x484A4954, kind, n, nEx, nCols, nExp, acc0, extras.., cols (n words each).., expected.., fuelBefore, fuelAfter]
-- kind: 0 list map/filter (expected = k : out), 1 list fold (= [r]),
--       2 vec map/filter (= k : out), 3 vec fold (= [r]),
--       4 vecmapr (= nOuts : out columns concatenated)

xcheckDir :: IORef (Maybe FilePath)
xcheckDir = unsafePerformIO (lookupEnv "SOL_HJIT_XCHECK" >>= newIORef)
{-# NOINLINE xcheckDir #-}

caseSeq :: IORef Int
caseSeq = unsafePerformIO (newIORef 0)
{-# NOINLINE caseSeq #-}

-- the unit's column count is recorded at install time; boxed columns are
-- null pointers and dump as zeros so indices stay aligned
colsFor :: Int64 -> Ptr (Ptr Int64) -> Int -> IO [[Int64]]
colsFor addr cols n = do
  dir <- readIORef xcheckDir
  tbl <- readIORef symTable
  case (dir, M.lookup addr tbl) of
    (Just _, Just (_, nc)) -> do
      ps <- peekArray nc cols
      mapM (\p -> if p == nullPtr then pure (replicate n 0) else peekArray n p) ps
    _ -> pure []

captureFuel :: Ptr Int64 -> IO (Maybe Int64)
captureFuel p = readIORef xcheckDir >>= traverse (const (peek p))

xcheck :: Maybe Int64 -> Ptr Int64 -> Int64 -> Int -> [Int64] -> [[Int64]] -> Int64 -> Int64 -> [Int64] -> IO ()
xcheck initial pfuel addr kind extras colsIn n acc0 expected = do
  dir <- readIORef xcheckDir
  forM_ ((,) <$> dir <*> initial) $ \(d, fuelBefore) -> do
    fuelAfter <- peek pfuel
    tbl <- readIORef symTable
    forM_ (M.lookup addr tbl) $ \(sym, _) -> do
      k <- atomicModifyIORef' caseSeq (\c -> (c + 1, c))
      let ws = [0x484A4954, fromIntegral kind, n, fromIntegral (length extras), fromIntegral (length colsIn), fromIntegral (length expected), acc0]
              ++ extras ++ concat colsIn ++ expected ++ [fuelBefore, fuelAfter]
      withBinaryFile (d ++ "/" ++ sym ++ "." ++ show k ++ ".case") WriteMode $ \h ->
        withArrayLen ws $ \cnt p -> hPutBuf h p (cnt * 8)
