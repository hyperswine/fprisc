{-# LANGUAGE LambdaCase #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Sol.VM.Vector — JIT/GPU recursion schemes, vector builtins, matmul,
-- list sort, and MapLin/FixedMap dispatch for the Sol VM.

module Sol.VM.Vector where

import Control.Exception (evaluate)
import Control.Monad (foldM, forM_, when)
import qualified Data.Array as A
import Data.IORef
import Data.Int (Int64)
import qualified Data.Map.Strict as M
import Data.Maybe (isNothing)
import Data.Word (Word8)
import Foreign.ForeignPtr (castForeignPtr, mallocForeignPtrArray, withForeignPtr)
import Foreign.Marshal.Alloc (alloca)
import Foreign.Marshal.Array (peekArray)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek, peekElemOff, poke, pokeElemOff)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Float (castDoubleToWord64, castWord64ToDouble)
import Sol.Bytecode (ArithOp (..), BProg)
import Sol.Diagnostic
import Sol.Hal (vmPanic)
import qualified Sol.Gpu as Gpu
import Sol.HandJIT
import Codegen.Eval (SolFallback (..), solClassifyFuel)
import Sol.Lang (Name)
import qualified Sol.Lang as Lang
import qualified Sol.MapLin as MM
import Sol.Val
import System.Environment (lookupEnv)
import System.IO.Unsafe (unsafePerformIO)
import Compiler.Switch (envSwitch)

data VecHooks = VecHooks
  { vhApply :: Value -> Value -> IO Value,
    vhArith :: ArithOp -> Value -> Value -> IO Value,
    vhProg :: BProg,
    vhCore :: Lang.Prog,
    vhJit :: Maybe JitCtx,
    vhGpu :: Maybe Gpu.GpuCtx,
    vhFuel :: IORef Int,
    vhPreempts :: IORef Int,
    vhFuelQuantum :: Int
  }

-- the FixedMap engine's reads, in-place writes and removals are MapLin's own
fixedShared :: Name -> Maybe Name
fixedShared g = case g of
  _ | g `elem` ["fixedmapSlot", "fixedmapValueAt", "fixedmapSetAt", "fixedmapRemoveAt", "fixedmapRemove", "fixedmapSize", "fixedmapFold", "fixedmapToList", "fixedmapFree"] ->
        Just ("mapLin" ++ drop (length ("fixedmap" :: String)) g)
  _ -> Nothing

-- ---- typed marshalling for the JIT boundary --------------------------------

d2b :: Double -> Int64
d2b = fromIntegral . castDoubleToWord64

b2d :: Int64 -> Double
b2d = castWord64ToDouble . fromIntegral

-- classify a list for the typed tier: all-VInt rides as i64s (JI); any
-- VNum promotes every element to f64 bits — all-VNum is JD, a mixture is
-- JW (each element COULD have been an Int the interpreter would keep exact)
fitsI64 :: Integer -> Bool
fitsI64 i = i >= toInteger (minBound :: Int64) && i <= toInteger (maxBound :: Int64)

toTyped :: Value -> Maybe (JTy, [Int64])
toTyped v0 = do
  xs <- nums v0
  -- classify by what the elements ARE, never by what they are not: a
  -- list of NON-numbers (rows, records, strings) must bail to the
  -- interpreter.  The old "not an Int => Double" read classified a
  -- list of lists as JD and encoded every element as 0 bits -- any
  -- boxed-element map/filter/fold over the JIT threshold silently
  -- computed on zeros (the NN's row lists were the first witness).
  ety <-
    if all isI xs
      then if all fitsInt xs then Just JI else Nothing
      else
        if all isD xs
          then Just JD
          else if all (\x -> isI x || isD x) xs then Just JW else Nothing
  pure (ety, map (enc ety) xs)
  where
    nums (VData t 1 [x, r]) | t == listT = (x :) <$> nums r
    nums (VData t 0 []) | t == listT = Just []
    nums _ = Nothing
    isI VInt {} = True
    isI _ = False
    fitsInt (VInt i) = fitsI64 i
    fitsInt _ = False
    isD VNum {} = True
    isD _ = False
    enc JI (VInt i) = fromIntegral i
    enc _ (VInt i) = d2b (intToDouble i)
    enc _ (VNum d) = d2b d
    enc _ _ = 0

valBits :: JTy -> Value -> Int64
valBits JI (VInt a) = fromIntegral a
valBits _ (VInt a) = d2b (intToDouble a)
valBits _ (VNum d) = d2b d
valBits _ v = maybe 0 fst (boolBits v)

-- A Bool rides in and out of a kernel as 0 or 1 (JT). It must come back as
-- True or False: the Int 1 is not True to a `case`, an `if` or ==.
bitsVal :: JTy -> Int64 -> Value
bitsVal JI r = VInt (fromIntegral r)
bitsVal JT r = vBool (r /= 0)
bitsVal _ r = VNum (b2d r)

boolBits :: Value -> Maybe (Int64, JTy)
boolBits (VData t v []) | t == boolT = Just (fromIntegral v, JT)
boolBits _ = Nothing

accTyOf :: Maybe Value -> Maybe JTy
accTyOf Nothing = Just JI
accTyOf (Just (VInt i)) = if fitsI64 i then Just JI else Nothing
accTyOf (Just (VNum _)) = Just JD
accTyOf (Just v) = snd <$> boolBits v

kindTy :: ColKind -> JTy
kindTy KInt = JI
kindTy KNum = JD
kindTy KBox = JW -- marker: unloadable; jitOKVec rejects any touch

-- the column a kernel's result belongs in: Bools are boxed, as `kindOf` says
tyKind :: JTy -> ColKind
tyKind JI = KInt
tyKind JT = KBox
tyKind _ = KNum

schemeArities :: M.Map Name Int
schemeArities = M.fromList [("map", 2), ("filter", 2), ("foldl", 3)]

jitThreshold :: Int
jitThreshold = 64

-- ---- recursion schemes: the JIT tier ---------------------------------------
--
-- map / filter / foldl are the only calls the JIT ever sees, and only when:
--   * the list is all unboxed ints and longer than jitThreshold
--   * the element function is an unapplied top-level supercombinator whose
--     call closure is arithmetic-only Core (checked in JIT.jittable)
-- Everything else falls back to the interpreted loop below. The schemes are
-- bounded by construction (one call per element), so they need no
-- preemption; fuel is still counted — reified into the native code — and
-- the cell is reconciled with the VM's counter around the pure native call.

schemeCallWith :: VecHooks -> Name -> [Value] -> IO Value
schemeCallWith vh name args = case (name, args) of
  ("map", [f, xs]) -> viaJit "map" f xs Nothing (interpMap f xs)
  ("filter", [f, xs]) -> viaJit "filter" f xs Nothing (interpFilter f xs)
  ("foldl", [f, z, xs]) -> viaJit "foldl" f xs (Just z) (interpFold f z xs)
  _ -> vmPanic (name ++ ": bad arguments")
  where
    viaJit scheme f xs macc fallback = viaGpu scheme f xs macc fallback
    viaGpu scheme f xs macc fallback
      | scheme == "map",
        Just gc <- vhGpu vh,
        Just g <- unappliedFn f,
        VData _ 1 [VNum {}, _] <- xs, -- avoid unpacking integer lists twice
        Just (JD, bits) <- toTyped xs,
        length bits >= Gpu.gpuMinLen,
        Just src <- Gpu.glslOfFn (vhCore vh) g 0 = do
          r <- Gpu.gpuMapF64 gc src [] (map b2d' bits)
          case r of
            Just out -> do
              verbose ("[gpu] map<" ++ g ++ "> n=" ++ show (length bits) ++ " (f64 compute shader)")
              pure (foldr (\d acc -> VData listT 1 [VNum d, acc]) (VData listT 0 []) out)
            Nothing -> viaJit' scheme f xs macc fallback -- backend declined: JIT tier
      | otherwise = viaJit' scheme f xs macc fallback
    b2d' = castWord64ToDouble . fromIntegral
    viaJit' scheme f xs macc fallback =
      case (vhJit vh, unappliedFn f) of
        (Just jc, Just g) -> do
          tc0 <- if jitStatsOn jc then getMonotonicTimeNSec else pure 0
          mtyped <- evaluate (toTyped xs)
          let mlen = fmap (length . snd) mtyped
          _ <- evaluate mlen
          when (jitStatsOn jc) $ getMonotonicTimeNSec >>= \tc1 -> jitAddConvertNs jc (tc1 - tc0)
          case mtyped of
            Just (ety, bits)
              | length bits >= jitThreshold,
                Just aty0 <- accTyOf macc,
                -- map/filter over MIXED lists bail: the promoted elements lose
                -- which ones the interpreter would keep as exact VInts
                not (ety == JW && scheme /= "foldl") ->
                  compileScheme jc (vhCore vh) scheme g ety aty0 >>= \case
                    Nothing -> jitIncDecline jc >> fallback -- not jittable: interpreter's job
                    Just (addr, accTy, retTy) -> do
                      res <- withFuelCellWith vh $ \pfuel ->
                        if scheme == "foldl"
                          then do
                            let Just a0 = macc
                            tk0 <- if jitStatsOn jc then getMonotonicTimeNSec else pure 0
                            r <- runFold addr pfuel (valBits accTy a0) bits
                            when (jitStatsOn jc) $ getMonotonicTimeNSec >>= \tk1 -> jitAddKernelNs jc (tk1 - tk0)
                            pure (bitsVal retTy r)
                          else do
                            tk0 <- if jitStatsOn jc then getMonotonicTimeNSec else pure 0
                            (_, out) <- runListScheme (if scheme == "map" then Just jc else Nothing) addr pfuel bits
                            when (jitStatsOn jc) $ getMonotonicTimeNSec >>= \tk1 -> jitAddKernelNs jc (tk1 - tk0)
                            let outTy = if scheme == "map" then retTy else ety
                            pure (foldr (\x acc -> VData listT 1 [bitsVal outTy x, acc]) (VData listT 0 []) out)
                      case res of
                        Just v -> pure v
                        Nothing -> do
                          jitIncOverflow jc
                          verbose ("[jit] " ++ scheme ++ "<" ++ g ++ "> stopped (i64 overflow, division by zero or error); rerunning in the interpreter")
                          fallback
            Just (_, bits) | length bits >= jitThreshold -> jitIncDecline jc >> fallback
            _ -> fallback
        _ -> fallback

    unappliedFn (VPap g [] _) | M.member g (vhProg vh) = Just g
    unappliedFn _ = Nothing

    interpMap f = go
      where
        go (VData t 1 [x, r]) | t == listT = do
          y <- vhApply vh f x
          rest <- go r
          pure (VData listT 1 [y, rest])
        go (VData t 0 []) | t == listT = pure (VData listT 0 [])
        go v = vmPanic ("map: not a list: " ++ render v)
    interpFilter f = go
      where
        go (VData t 1 [x, r]) | t == listT = do
          keep <- vhApply vh f x
          rest <- go r
          case keep of
            VData bt 1 [] | bt == boolT -> pure (VData listT 1 [x, rest])
            VData bt 0 [] | bt == boolT -> pure rest
            VInt n -> pure (if n /= 0 then VData listT 1 [x, rest] else rest)
            v -> vmPanic ("filter: predicate returned non-bool: " ++ render v)
        go (VData t 0 []) | t == listT = pure (VData listT 0 [])
        go v = vmPanic ("filter: not a list: " ++ render v)
    interpFold f = go
      where
        go acc (VData t 1 [x, r]) | t == listT = do
          acc' <- vhApply vh f acc >>= \pf -> vhApply vh pf x
          go acc' r
        go acc (VData t 0 []) | t == listT = pure acc
        go _ v = vmPanic ("foldl: not a list: " ++ render v)

-- a scheme function is JIT-callable if it's a top-level supercombinator
-- with the right number of args REMAINING and every already-captured arg
-- is an unboxed int (delivered as the dual's extras)
jitCallableWith :: Lang.Prog -> String -> Value -> Maybe (Name, [(Int64, JTy)])
jitCallableWith core scheme f = case f of
  VPap g revArgs remaining
    | M.member g core,
      remaining == (if scheme == "vecfold" then 2 else 1),
      Just is <- mapM toTV (reverse revArgs) ->
        Just (g, is)
  _ -> Nothing
  where
    -- captured scalars carry their own definite type: a VNum weight rides
    -- as f64 bits, a VInt as a plain i64, a Bool as 0 or 1 (typed inside the
    -- driver)
    toTV (VInt i) = if fitsI64 i then Just (fromIntegral i, JI) else Nothing
    toTV (VNum d) = Just (d2b d, JD)
    toTV v = boolBits v

-- hand the native code a fuel cell; reconcile with the VM counter after.
-- Native code only decrements (accounting, per the function-entry contract);
-- exhaustion mid-scheme is impossible to act on there — which is fine,
-- because the schemes are bounded — so the refill/preempt bookkeeping
-- happens here, once, on return. Returns Nothing when the native kernel
-- stopped, signalling the caller to re-run in the interpreter: past i64 it
-- computes the exact answer, and for a division by zero or an `error` it
-- raises the panic in the program's own words. Kernels are pure, so running
-- one again changes nothing.
withFuelCellWith :: VecHooks -> (Ptr Int64 -> IO a) -> IO (Maybe a)
withFuelCellWith vh body = alloca $ \p -> do
  f0 <- readIORef (vhFuel vh)
  poke p (fromIntegral f0)
  r <- body p
  f1 <- peek p
  case solClassifyFuel f1 of
    SFTrap -> pure Nothing
    SFDivZero -> pure Nothing
    SFOverflow -> pure Nothing
    _ -> do
      if f1 <= 0
        then do
          modifyIORef' (vhPreempts vh) (+ 1)
          writeIORef (vhFuel vh) (vhFuelQuantum vh)
        else writeIORef (vhFuel vh) (fromIntegral f1)
      pure (Just r)

getEnvDebug :: Bool
getEnvDebug = unsafePerformIO (envSwitch False "SOL_JIT_DEBUG")
{-# NOINLINE getEnvDebug #-}

-- ---- the Vector builtins ----------------------------------------------------
--
-- Vector is LINEAR (prelude declares `Vector 1`), so in-place mutation is
-- sound: push/set mutate the store and hand the same reference back as the
-- "new" vector; the old binding is statically dead. All arg orders put the
-- vector LAST for |> pipelines: `v |> Vector.push 3 |> Vector.map inc`.
--
-- Vector.map / Vector.filter / Vector.fold are the DUAL schemes: over the JIT
-- threshold with an arithmetic element function they compile against the
-- SoA layout (element access becomes column loads — see JIT.compileVecScheme)
-- and run on the lent column pointers with zero marshalling. Otherwise they
-- RECONSTRUCT each element from the columns and apply the function in the
-- interpreter — the documented slower path, same one explicit pattern
-- matching and `!`/Vector.get take.

vecCallWith :: VecHooks -> Name -> [Value] -> IO Value
vecCallWith vh name args = case (name, args) of
  ("Vector.Lin.new", [_]) -> newVec
  -- the persistent Vector: an immutable array; set/push copy, nothing threads
  ("Vector.fromList", [xs]) -> do
    let go (VData t 1 [x, rest]) acc | t == listT = go rest (x : acc)
        go (VData t 0 []) acc | t == listT = pure (reverse acc)
        go bad _ = vmPanic ("Vector.fromList: not a list: " ++ render bad)
    ys <- go xs []
    pure (pvec ys)
  ("Vector.toList", [VPVec a]) -> pure (foldr (\x acc -> VData listT 1 [x, acc]) (VData listT 0 []) (A.elems a))
  ("Vector.len", [VPVec a]) -> pure (VInt (fromIntegral (length a)))
  ("Vector.get", [VInt i, VPVec a]) -> do
    vecIndex "Vector.get" i (length a)
    pure (a A.! fromIntegral i)
  ("Vector.set", [VInt i, x, VPVec a]) -> do
    vecIndex "Vector.set" i (length a)
    pure (VPVec (a A.// [(fromIntegral i, x)]))
  ("Vector.push", [x, VPVec a]) -> pure (pvec (A.elems a ++ [x]))
  ("Vector.map", [f, VPVec a]) -> pvec <$> mapM (vhApply vh f) (A.elems a)
  ("Vector.fold", [f, z, VPVec a]) -> foldM (\acc x -> vhApply vh f acc >>= \g -> vhApply vh g x) z (A.elems a)
  ("Vector.filter", [f, VPVec a]) -> do
    keep <- mapM (\x -> (\b -> (b, x)) <$> vhApply vh f x) (A.elems a)
    pure (pvec [x | (VData 1 1 [], x) <- keep])
  ("Vector.Lin.freeze", [VVec r]) -> pvec <$> toListVec r
  -- bulk construction at NATIVE speed: the push-per-element fill loop is
  -- interpreted bytecode and dominates ML-scale pipelines; range + a
  -- JIT/GPU map is the fast spelling of "generate n samples"
  ("Vector.Lin.range", [VInt lo, VInt hi])
    | hi < lo -> vecRange 0 0
    | hi - lo >= toInteger (maxBound :: Int) `div` 8 -> vmPanic "Vector.Lin.range: more elements than a vector holds"
    | fitsI64 lo, fitsI64 hi -> vecRange (fromInteger lo) (fromInteger (hi - lo + 1))
    | otherwise -> do
        v <- newVec
        let VVec r = v
        forM_ [lo .. hi] (pushVec r . VInt)
        pure v
  ("Pixel.tint", [VInt tint, VInt weight, v@(VVec r)]) -> do
    when (tint < 0 || tint > 0xffffff || weight < 0 || weight > 255) $
      vmPanic "Pixel.tint: expected RGB24 tint and weight 0..255"
    st <- readIORef r
    selected <- lookupEnv "SOL_METAL"
    mode <- case selected of
      Nothing -> pure 0
      Just "cpu" -> pure 0
      Just "metal" -> pure 2
      _ -> vmPanic "SOL_METAL must be cpu or metal"
    case (vLen st, vCols st, vRep st) of
      (0, _, _) -> pure v
      (n, [CI _ fp], RScalar KInt) -> do
        status <- withForeignPtr fp $ \ptr ->
          Gpu.pixelTint ptr (fromIntegral n) (fromIntegral tint) (fromIntegral weight) mode
        case status of
          -2 -> vmPanic "Pixel.tint: expected unsigned 32-bit pixels"
          -1 -> vmPanic "Pixel.tint: Metal dispatch unavailable or failed"
          _ -> pure v
      _ -> vmPanic "Pixel.tint: expected unsigned 32-bit pixels"
  ("Vector.Lin.push", [x, VVec r]) -> pushVec r x >> pure (VVec r)
  ("Vector.Lin.len", [VVec r]) -> do n <- lenVec r; pure (VData 4 0 [VInt (fromIntegral n), VVec r])
  ("Vector.Lin.get", [VInt i, VVec r]) -> do
    lenVec r >>= vecIndex "Vector.Lin.get" i
    x <- getVec r (fromInteger i) -- 0-based like list !
    pure (VData 4 0 [x, VVec r])
  ("Vector.Lin.set", [VInt i, x, VVec r]) -> do
    lenVec r >>= vecIndex "Vector.Lin.set" i
    setVec r (fromInteger i) x
    pure (VVec r)
  -- n bytes from `from` as a string, and the vector back (std/binary's
  -- Bytes.pack; native Vector.pack): each element's low 8 bits is one byte
  ("Vector.Lin.pack", [VInt from, VInt n, VVec r]) -> do
    len <- lenVec r
    when (from < 0 || n < 0 || from + n > toInteger len) $
      vmPanic ("Vector.Lin.pack: range " ++ show from ++ "+" ++ show n ++ " outside a vector of " ++ show len)
    let lo = fromInteger from; cnt = fromInteger n
    xs <- mapM (getVec r) [lo .. lo + cnt - 1]
    let byte (VInt k) = fromIntegral (k `mod` 256) :: Word8
        byte bad = error ("Vector.Lin.pack: not an Int: " ++ render bad)
    pure (VData 4 0 [VStr (decodeRoundTrip (map byte xs)), VVec r])
  ("Vector.Lin.free", [VVec _]) -> pure vUnit -- ForeignPtr finalizers reclaim
  -- Intent: dup returns independent mutable stores. The checker has
  -- already excluded elements that cannot themselves be shared.
  ("Vector.Lin.dup", [v@(VVec r)]) -> do
    copy@(VVec dst) <- newVec
    n <- lenVec r
    forM_ [0..n-1] $ \i -> getVec r i >>= pushVec dst
    pure (VData 4 0 [v,copy])
  ("Vector.Lin.Experimental.iota", [VInt n]) -> do
    v@(VVec dst) <- newVec
    forM_ [0..n-1] (pushVec dst . VInt)
    pure v
  -- the operator surface (VecOps in the prelude): elementwise + - *,
  -- the dot product, and scalar scaling -- both operands are consumed
  ("Vector.Lin.Experimental.zipAdd", [VVec a, VVec b]) -> vecZipWith (vhArith vh) OAdd a b
  ("Vector.Lin.Experimental.zipSub", [VVec a, VVec b]) -> vecZipWith (vhArith vh) OSub a b
  ("Vector.Lin.Experimental.zipMul", [VVec a, VVec b]) -> vecZipWith (vhArith vh) OMul a b
  ("Vector.Lin.Experimental.dot", [VVec a, VVec b]) -> vecDotWith (vhArith vh) a b
  ("Vector.Lin.Experimental.scale", [k, VVec v]) -> vecScaleWith (vhArith vh) k v
  ("Vector.Lin.toList", [VVec r]) -> do
    xs <- toListVec r
    pure (foldr (\x acc -> VData listT 1 [x, acc]) (VData listT 0 []) xs)
  ("Vector.Lin.fromList", [xs]) -> do
    v <- newVec
    let VVec r = v
        go (VData t 1 [x, rest]) | t == listT = pushVec r x >> go rest
        go (VData t 0 []) | t == listT = pure ()
        go bad = vmPanic ("Vector.Lin.fromList: not a list: " ++ render bad)
    go xs
    pure v
  -- List.sortWith's engine (std/list.fpr; native: runtime.c sortListWith):
  -- a stable bottom-up merge, `cmp y x` with y from the later run, y first
  -- only when Less
  ("sortListWith", [f, xs]) -> do
    let items (VData t 1 [x, rest]) | t == listT = x : items rest
        items _ = []
        less y x = do
          g <- vhApply vh f y
          o <- vhApply vh g x
          pure (case o of VData _ 0 [] -> True; _ -> False)
        merge as [] = pure as
        merge [] bs = pure bs
        merge (x : xr) (y : yr) = do
          yFirst <- less y x
          if yFirst then (y :) <$> merge (x : xr) yr else (x :) <$> merge xr (y : yr)
        pairs (a : b : rest) = (:) <$> merge a b <*> pairs rest
        pairs rest = pure rest
        sortRuns [] = pure []
        sortRuns [one] = pure one
        sortRuns runs = pairs runs >>= sortRuns
    sorted <- sortRuns (map (: []) (items xs))
    pure (foldr (\x acc -> VData listT 1 [x, acc]) (VData listT 0 []) sorted)
  -- std/map's trie node by field number (native: runtime/prims.inc); nodeSet
  -- answers a copy here, which is what an owned node's in-place store means
  ("nodeGet", [VInt i, VData _ _ fs]) | i >= 0, fromIntegral i < length fs -> pure (fs !! fromIntegral i)
  ("nodeWith", [_, VInt i, VData t c fs, v]) | i >= 0, fromIntegral i < length fs -> pure (VData t c (take (fromIntegral i) fs ++ v : drop (fromIntegral i + 1) fs))
  ("nodeSet", [VInt i, VData t c fs, v]) | i >= 0, fromIntegral i < length fs -> pure (VData t c (take (fromIntegral i) fs ++ v : drop (fromIntegral i + 1) fs))
  -- std/map's Map 1 engine (Sol.MapLin; native: runtime/vec.c)
  ("mapLinStrings", [VInt n]) -> MM.newMapLin True n
  ("mapLinInts", [VInt n]) -> MM.newMapLin False n
  ("mapLinReserve", [VInt n, m@(VMapLin r)]) -> MM.mmReserve n r >> pure m
  ("mapLinInsert", [k, v, m@(VMapLin r)]) -> MM.mmInsert k v r >> pure m
  ("mapLinInsertWith", [f, k, v, m@(VMapLin r)]) ->
    MM.mmInsertWith (\old new -> vhApply vh f old >>= \g -> vhApply vh g new) k v r >> pure m
  ("mapLinSlot", [k, m@(VMapLin r)]) -> do i <- MM.mmSlot k r; pure (VData 4 0 [VInt i, m])
  ("mapLinValueAt", [VInt i, m@(VMapLin r)]) -> do v <- MM.mmValueAt i r; pure (VData 4 0 [v, m])
  ("mapLinSetAt", [VInt i, v, m@(VMapLin r)]) -> MM.mmSetAt i v r >> pure m
  ("mapLinRemoveAt", [VInt i, m@(VMapLin r)]) -> MM.mmRemoveAt i r >> pure m
  ("mapLinRemove", [k, m@(VMapLin r)]) -> MM.mmRemove k r >> pure m
  ("mapLinSize", [m@(VMapLin r)]) -> do n <- MM.mmSize r; pure (VData 4 0 [VInt n, m])
  ("mapLinCapacity", [m@(VMapLin r)]) -> do n <- MM.mmCapacity r; pure (VData 4 0 [VInt n, m])
  ("mapLinFold", [f, z, m@(VMapLin r)]) -> do
    es <- MM.mmEntries r
    let step acc (k, v) = vhApply vh f acc >>= \g -> vhApply vh g k >>= \h -> vhApply vh h v
        go acc [] = pure acc
        go acc (e : rest) = step acc e >>= \acc' -> go acc' rest
    out <- go z es
    pure (VData 4 0 [out, m])
  ("mapLinToList", [m@(VMapLin r)]) -> do
    es <- MM.mmEntries r
    pure (VData 4 0 [foldr (\(k, v) acc -> VData listT 1 [VData 4 0 [k, v], acc]) (VData listT 0 []) es, m])
  ("mapLinFree", [VMapLin _]) -> pure vUnit
  -- std/fixedmap's engine: the same table with an entry limit (Sol.MapLin)
  ("fixedmapStrings", [VInt n]) -> MM.newFixedMap True n
  ("fixedmapInts", [VInt n]) -> MM.newFixedMap False n
  ("fixedmapInsert", [k, v, m@(VMapLin r)]) -> do ok <- MM.fmInsert k v r; pure (VData 4 0 [VInt (if ok then 1 else 0), m])
  ("fixedmapInsertWith", [f, k, v, m@(VMapLin r)]) -> do
    ok <- MM.fmInsertWith (\old new -> vhApply vh f old >>= \g -> vhApply vh g new) k v r
    pure (VData 4 0 [VInt (if ok then 1 else 0), m])
  ("fixedmapCapacity", [m@(VMapLin r)]) -> do n <- MM.fmCapacity r; pure (VData 4 0 [VInt n, m])
  ("fixedmapGrowable", [m@(VMapLin r)]) -> MM.fmGrowable r >> pure m
  (g, as) | Just g' <- fixedShared g -> vecCallWith vh g' as
  ("Vector.Lin.map", [f, VVec r]) -> vecSchemeWith vh "vecmap" f Nothing r
  ("Vector.Lin.filter", [f, VVec r]) -> vecSchemeWith vh "vecfilter" f Nothing r
  ("Vector.Lin.fold", [f, z, VVec r]) -> vecSchemeWith vh "vecfold" f (Just z) r
  ("Vector.Lin.mmul", [VInt r, VInt k, VInt c, VVec va, VVec vb]) ->
    vecMatmulWith (vhArith vh) (nearInt r) (nearInt k) (nearInt c) va vb
  _ -> vmPanic (name ++ ": bad arguments (is the vector argument last?)")

-- ---- native matmul: lib/matrix's cells-column product ----------------------
-- a: ra x ka row-major cells, b: ka x cb row-major cells -> out ra x cb,
-- both operands threaded back (the matrices stay linear).  The FAST path
-- (both cells columns unboxed f64) is an unboxed triple loop whose inner
-- accumulation is mDot's exact fold shape -- k DESCENDING, seeded by the
-- exact-zero base -- so the result is BIT-IDENTICAL to the interpreted
-- list algebra it replaces.  Every other layout takes the GENERAL path:
-- the same cell loop over reconstructed Values through the VM's own
-- `arith`, so exact-Integer products stay exact bignums and mixed-type
-- cells panic exactly where the interpreter would.
vecMatmulWith :: (ArithOp -> Value -> Value -> IO Value) -> Int -> Int -> Int -> IORef VecStore -> IORef VecStore -> IO Value
vecMatmulWith arithFn ra ka cb sra srb = do
  sa <- readIORef sra
  sb <- readIORef srb
  when (vLen sa /= ra * ka || vLen sb /= ka * cb) $
    vmPanic ("Vector.Lin.mmul: cells/dims mismatch (a: " ++ show (vLen sa) ++ " cells vs " ++ show ra ++ "x" ++ show ka
             ++ ", b: " ++ show (vLen sb) ++ " cells vs " ++ show ka ++ "x" ++ show cb ++ ")")
  out <- case (vRep sa, vCols sa, vRep sb, vCols sb) of
    (RScalar KNum, [CD _ fpa], RScalar KNum, [CD _ fpb]) -> do
      when getEnvDebug $ diagnostic ("[mmul] native f64 " ++ show ra ++ "x" ++ show ka ++ " * " ++ show ka ++ "x" ++ show cb)
      fpo <- mallocForeignPtrArray (max 1 (ra * cb))
      withForeignPtr fpa $ \pa -> withForeignPtr fpb $ \pb -> withForeignPtr fpo $ \po ->
        forM_ [0 .. ra - 1] $ \i ->
          forM_ [0 .. cb - 1] $ \j -> do
            let go k acc
                  | k < 0 = pure acc
                  | otherwise = do
                      x <- peekElemOff pa (i * ka + k)
                      y <- peekElemOff pb (k * cb + j)
                      go (k - 1) (x * y + acc)
            s <- go (ka - 1) (0 :: Double)
            pokeElemOff po (i * cb + j) s
      VVec <$> newIORef (VecStore (ra * cb) [CD (max 1 (ra * cb)) fpo] (RScalar KNum))
    _ -> do
      o <- newVec
      let VVec ro = o
      forM_ [0 .. ra - 1] $ \i ->
        forM_ [0 .. cb - 1] $ \j -> do
          let go k acc
                | k < 0 = pure acc
                | otherwise = do
                    x <- getVec sra (i * ka + k)
                    y <- getVec srb (k * cb + j)
                    xy <- arithFn OMul x y
                    acc' <- arithFn OAdd xy acc
                    go (k - 1) acc'
          s <- go (ka - 1) (VInt 0)
          pushVec ro s
      pure o
  pure (VData 5 0 [out, VVec sra, VVec srb])

-- elementwise zip of two columns (f64 fast path when both are unboxed
-- KNum columns; the exact/boxed path goes through `arith`, so integer
-- vectors stay exact bignums)
vecZipWith :: (ArithOp -> Value -> Value -> IO Value) -> ArithOp -> IORef VecStore -> IORef VecStore -> IO Value
vecZipWith arithFn op sra srb = do
  sa <- readIORef sra
  sb <- readIORef srb
  let n = vLen sa
  when (vLen sb /= n) $ vmPanic ("Vec zip: lengths differ (" ++ show n ++ " vs " ++ show (vLen sb) ++ ")")
  case (vRep sa, vCols sa, vRep sb, vCols sb) of
    (RScalar KNum, [CD _ fpa], RScalar KNum, [CD _ fpb]) -> do
      fpo <- mallocForeignPtrArray (max 1 n)
      withForeignPtr fpa $ \pa -> withForeignPtr fpb $ \pb -> withForeignPtr fpo $ \po ->
        forM_ [0 .. n - 1] $ \i -> do
          x <- peekElemOff pa i
          y <- peekElemOff pb i
          pokeElemOff po i (case op of OAdd -> x + y; OSub -> x - y; _ -> x * y)
      VVec <$> newIORef (VecStore n [CD (max 1 n) fpo] (RScalar KNum))
    _ -> do
      o <- newVec
      let VVec ro = o
      forM_ [0 .. n - 1] $ \i -> do
        x <- getVec sra i
        y <- getVec srb i
        arithFn op x y >>= pushVec ro
      pure o

vecDotWith :: (ArithOp -> Value -> Value -> IO Value) -> IORef VecStore -> IORef VecStore -> IO Value
vecDotWith arithFn sra srb = do
  sa <- readIORef sra
  sb <- readIORef srb
  let n = vLen sa
  when (vLen sb /= n) $ vmPanic ("Vector.Lin.Experimental.dot: lengths differ (" ++ show n ++ " vs " ++ show (vLen sb) ++ ")")
  case (vRep sa, vCols sa, vRep sb, vCols sb) of
    (RScalar KNum, [CD _ fpa], RScalar KNum, [CD _ fpb]) ->
      withForeignPtr fpa $ \pa -> withForeignPtr fpb $ \pb -> do
        -- k descending from the exact-zero base: the same accumulation
        -- order as Vector.mmul's inner loop, so a 1xN * Nx1 product agrees
        let go k acc
              | k < 0 = pure acc
              | otherwise = do
                  x <- peekElemOff pa k
                  y <- peekElemOff pb k
                  go (k - 1) (x * y + acc)
        VNum <$> go (n - 1) (0 :: Double)
    _ -> do
      let go k acc
            | k < 0 = pure acc
            | otherwise = do
                x <- getVec sra k
                y <- getVec srb k
                xy <- arithFn OMul x y
                arithFn OAdd xy acc >>= go (k - 1)
      go (n - 1) (VInt 0)

vecScaleWith :: (ArithOp -> Value -> Value -> IO Value) -> Value -> IORef VecStore -> IO Value
vecScaleWith arithFn k srv = do
  sv <- readIORef srv
  let n = vLen sv
  case (k, vRep sv, vCols sv) of
    (VNum kd, RScalar KNum, [CD _ fpv]) -> do
      fpo <- mallocForeignPtrArray (max 1 n)
      withForeignPtr fpv $ \pv -> withForeignPtr fpo $ \po ->
        forM_ [0 .. n - 1] $ \i -> peekElemOff pv i >>= pokeElemOff po i . (kd *)
      VVec <$> newIORef (VecStore n [CD (max 1 n) fpo] (RScalar KNum))
    _ -> do
      o <- newVec
      let VVec ro = o
      forM_ [0 .. n - 1] $ \i -> getVec srv i >>= arithFn OMul k >>= pushVec ro
      pure o

vecSchemeWith :: VecHooks -> String -> Value -> Maybe Value -> IORef VecStore -> IO Value
vecSchemeWith vh scheme f macc r = do
  st <- readIORef r
  n <- lenVec r
  case (vhJit vh, jitCallableWith (vhCore vh) scheme f) of
    (Just _, Just (g, ex)) | getEnvDebug -> diagnostic ("[jit-debug] " ++ scheme ++ " f=" ++ g ++ " extras=" ++ show (length ex) ++ " n=" ++ show n ++ " layout=" ++ maybe "?" (\(_, _, sg) -> sg) (layoutInfo st))
    (Just _, Nothing) | getEnvDebug -> diagnostic ("[jit-debug] " ++ scheme ++ " fn not JIT-callable: " ++ render f)
    _ -> pure ()
  -- GPU tier: fires ONLY when every gate passes — availability, purity
  -- (the helper translates to GLSL exactly when it is in the safe
  -- arithmetic fragment), exactness (single f64 column: GLSL doubles do
  -- the same IEEE arithmetic as the JIT), and size (n >= SOL_GPU_MIN:
  -- below the SSBO round-trip crossover the JIT wins).  Declines fall
  -- through to the JIT, which falls through to the interpreter.
  gpu <- case (vhGpu vh, jitCallableWith (vhCore vh) scheme f, layoutInfo st) of
    (Just gc, Just (g, ex), Just (_, [KNum], _))
      | scheme == "vecmap",
        n >= Gpu.gpuMinLen,
        -- captured scalars ride double uniforms; only f64 captures keep
        -- the bit-identical contract (an exact-Int capture could be used
        -- in exact-int arithmetic the shader would silently double-ize)
        all ((== JD) . snd) ex,
        Just src <- Gpu.glslOfFn (vhCore vh) g (length ex) ->
          withColPtrs st $ \colpp -> do
            colp <- peek colpp -- single column
            bits <- peekArray n colp
            res <- Gpu.gpuMapF64 gc src (map (b2d . fst) ex) (map b2d bits)
            case res of
              Nothing -> pure Nothing
              Just out -> do
                verbose ("[gpu] vecmap<" ++ g ++ "> n=" ++ show n
                          ++ (if null ex then "" else " +" ++ show (length ex) ++ " uniform capture(s)")
                          ++ " (f64 compute; gates: pure+f64+n>=" ++ show Gpu.gpuMinLen ++ ")")
                Just <$> vecFromNums out
    _ -> pure Nothing
  jitted <- case gpu of
   Just v -> pure (Just v)
   Nothing -> case vhJit vh of
    Just jc | n >= jitThreshold ->
      case (jitCallableWith (vhCore vh) scheme f, layoutInfo st, accTyOf macc) of
        (Just (g, extras), Just (scalar, ks, sig), Just aty0) ->
          compileVecScheme jc (vhCore vh) scheme g scalar (map kindTy ks) sig (map snd extras) aty0 >>= \case
            -- a map whose helper RETURNS a record has no scalar dual;
            -- try the multi-output vecmapr path (native SoA
            -- construction) before conceding to the interpreter
            Nothing
              | scheme == "vecmap" ->
                  compileVecMapR jc (vhCore vh) g scalar (map kindTy ks) sig (map snd extras) >>= \case
                    Nothing -> jitIncDecline jc >> pure Nothing
                    Just (addr, tid, ftys) -> do
                      res <- withColPtrs st $ \cols -> withFuelCellWith vh $ \pfuel ->
                        vecFromColsM n tid (map tyKind ftys) $ \outs -> do
                          tk0 <- if jitStatsOn jc then getMonotonicTimeNSec else pure 0
                          runVecMapR addr pfuel (map fst extras) cols n outs
                          when (jitStatsOn jc) $ getMonotonicTimeNSec >>= \tk1 -> jitAddKernelNs jc (tk1 - tk0)
                      when (isNothing res) (jitIncOverflow jc)
                      pure res
            Nothing -> jitIncDecline jc >> pure Nothing
            Just (addr, accTy, retTy) -> do
              res <- withColPtrs st $ \cols -> withFuelCellWith vh $ \pfuel ->
                case scheme of
                  "vecfold" -> do
                    let Just a0 = macc
                    tk0 <- if jitStatsOn jc then getMonotonicTimeNSec else pure 0
                    rv <- runVecFold addr pfuel (map fst extras) cols n (valBits accTy a0)
                    when (jitStatsOn jc) $ getMonotonicTimeNSec >>= \tk1 -> jitAddKernelNs jc (tk1 - tk0)
                    pure (bitsVal retTy rv)
                  "vecmap" -> do
                    tk0 <- if jitStatsOn jc then getMonotonicTimeNSec else pure 0
                    buf <- mallocForeignPtrArray n
                    withForeignPtr buf (runScalarMap jc (retTy == JI && not (isNothing (vhGpu vh))) addr pfuel (map fst extras) cols n)
                    when (jitStatsOn jc) $ getMonotonicTimeNSec >>= \tk1 -> jitAddKernelNs jc (tk1 - tk0)
                    let kind = tyKind retTy
                    col <- nativeCol n kind buf
                    VVec <$> newIORef (VecStore n [col] (RScalar kind))
                  _ -> do
                    tk0 <- if jitStatsOn jc then getMonotonicTimeNSec else pure 0
                    (_, idxs) <- runVecMapFilter addr pfuel (map fst extras) cols n
                    tk1 <- if jitStatsOn jc then getMonotonicTimeNSec else pure 0
                    when (jitStatsOn jc) $ jitAddKernelNs jc (tk1 - tk0)
                    v <- gatherRows r (map fromIntegral idxs)
                    when (jitStatsOn jc) $ getMonotonicTimeNSec >>= \tc1 -> jitAddConvertNs jc (tc1 - tk1)
                    pure v
              when (isNothing res) (jitIncOverflow jc)
              pure res
        _ -> jitIncDecline jc >> pure Nothing
    _ -> pure Nothing
  case jitted of
    Just v -> finish v
    Nothing -> interp n >>= finish
  where
    finish v = case scheme of
      "vecfold" -> pure (VData 4 0 [v, VVec r]) -- (acc, vector)
      _ -> pure v
    -- interpreted duals: reconstruct each row from the columns, apply f
    interp n = case scheme of
      "vecmap" -> do
        out <- newVec
        let VVec r' = out
        mapM_ (\i -> getVec r i >>= vhApply vh f >>= pushVec r') [0 .. n - 1]
        pure out
      "vecfilter" -> do
        keep <- filterIdx 0 n []
        gatherRows r (reverse keep)
      "vecfold" -> do
        let Just z = macc
        foldGo z 0 n
      _ -> vmPanic ("unknown vec scheme " ++ scheme)
      where
        filterIdx i lim acc
          | i >= lim = pure acc
          | otherwise = do
              x <- getVec r i
              kv <- vhApply vh f x
              let kept = case kv of
                    VData bt 1 [] | bt == boolT -> True
                    VData bt 0 [] | bt == boolT -> False
                    VInt k -> k /= 0
                    _ -> False
              filterIdx (i + 1) lim (if kept then i : acc else acc)
        foldGo acc i lim
          | i >= lim = pure acc
          | otherwise = do
              x <- getVec r i
              pf <- vhApply vh f acc
              acc' <- vhApply vh pf x
              foldGo acc' (i + 1) lim

-- the persistent Vector's cell
pvec :: [Value] -> Value
pvec xs = VPVec (A.listArray (0, length xs - 1) xs)

-- native's words (runtime/prims.inc fpr_trap_at): a program can read them
-- as the reason an actor ended
vecIndex :: String -> Integer -> Int -> IO ()
vecIndex who i len =
  when (i < 0 || i >= toInteger len) $
    vmPanic ("precondition violated: " ++ who ++ " requires (i >= 0 and i < " ++ show len ++ "), got i=" ++ shownInt i)
