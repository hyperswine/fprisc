{-# LANGUAGE LambdaCase #-}

-- SharedJitIR.hs: unit and differential tests for the shared Codegen.IR
-- SolJitIR profile (Phase 5: J2, J3, J4).
module Main (main) where

import qualified Codegen.IR as IR
import Codegen.Eval
import Codegen.Simplify (simplifySolProgram)
import Codegen.SolJit (SolTarget (..), assembleSolProgram)
import Codegen.Verify (verifyFnProfile, verifyProgramProfile)
import Control.Monad (forM_, unless, when)
import Data.Int (Int64)
import qualified Data.Map.Strict as M
import Data.Word (Word64)
import Foreign.Marshal.Array (allocaArray, peekArray, withArray)
import Foreign.Marshal.Utils (with)
import Foreign.Storable (peek)
import GHC.Float (castDoubleToWord64, castWord64ToDouble)
import qualified Sol.HandJIT as HJ
import Sol.JitCore (JTy (..))
import Sol.JitSSA
import qualified Sol.Metal as Metal
import qualified Sol.Parallel as Par
import Sol.Lang (Core (..), Prog)
import System.Exit (exitFailure)
import Type.Syntax (tBool, tF64, tInt)

assert :: String -> Bool -> IO ()
assert msg ok = unless ok $ do
  putStrLn ("FAIL: " ++ msg)
  exitFailure

assertRight :: Show e => String -> Either e a -> IO a
assertRight msg = \case
  Right a -> pure a
  Left e -> do
    putStrLn ("FAIL: " ++ msg ++ ": " ++ show e)
    exitFailure

assertLeft :: String -> Either a b -> IO ()
assertLeft msg = \case
  Left _ -> pure ()
  Right _ -> do
    putStrLn ("FAIL: expected Left for " ++ msg)
    exitFailure

-- Helper to build Sol Core AST nodes concisely
cApp2 :: String -> Core -> Core -> Core
cApp2 f a b = CApp (CApp (CVar f) a) b

cApp1 :: String -> Core -> Core
cApp1 f a = CApp (CVar f) a

-- Build memory buffers for evalSolProgram
mkBuf :: [Word64] -> M.Map Int64 Word64
mkBuf xs = M.fromList (zip [0 ..] xs)

mkIntBuf :: [Int64] -> M.Map Int64 Word64
mkIntBuf = mkBuf . map fromIntegral

mkF64Buf :: [Double] -> M.Map Int64 Word64
mkF64Buf = mkBuf . map castDoubleToWord64

readIntBuf :: SolMem -> Int -> Int -> [Int64]
readIntBuf mem bid len =
  let buf = M.findWithDefault M.empty bid mem
   in [fromIntegral (M.findWithDefault 0 (fromIntegral i) buf) | i <- [0 .. len - 1]]

readF64Buf :: SolMem -> Int -> Int -> [Double]
readF64Buf mem bid len =
  let buf = M.findWithDefault M.empty bid mem
   in [castWord64ToDouble (M.findWithDefault 0 (fromIntegral i) buf) | i <- [0 .. len - 1]]

-- ---------------------------------------------------------------------
-- 1. Profile verification tests (NativeIR vs SolJitIR)
-- ---------------------------------------------------------------------

testProfileVerification :: IO ()
testProfileVerification = do
  -- NativeIR rejects SolJitIR ops
  let solOpFn =
        IR.Fn "bad_native" ["x"] (IR.TRaw IR.W64) (IR.BId 0)
          [ IR.Block (IR.BId 0) [(IR.VId 0, IR.TRaw IR.W64)]
              [IR.Instr (Just (IR.VId 1, IR.TRaw IR.W64)) (IR.OConstRaw64 1)]
              (IR.TRet (IR.VId 1))
          ]
  assertLeft "NativeIR must reject OConstRaw64" (verifyFnProfile IR.NativeIR M.empty solOpFn)
  _ <- assertRight "SolJitIR accepts OConstRaw64" (verifyFnProfile IR.SolJitIR M.empty solOpFn)

  -- SolJitIR rejects NativeIR ops and types
  let nativeOpFn =
        IR.Fn "bad_sol" ["x"] IR.TInt (IR.BId 0)
          [ IR.Block (IR.BId 0) [(IR.VId 0, IR.TInt)]
              [IR.Instr (Just (IR.VId 1, IR.TInt)) (IR.OConstInt 1)]
              (IR.TRet (IR.VId 1))
          ]
  assertLeft "SolJitIR must reject TInt / OConstInt" (verifyFnProfile IR.SolJitIR M.empty nativeOpFn)
  _ <- assertRight "NativeIR accepts TInt / OConstInt" (verifyFnProfile IR.NativeIR M.empty nativeOpFn)

  -- SolJitIR rejects non-Local calls
  let foreignCallFn =
        IR.Fn "bad_call" ["x"] (IR.TRaw IR.W64) (IR.BId 0)
          [ IR.Block (IR.BId 0) [(IR.VId 0, IR.TRaw IR.W64)]
              [IR.Instr (Just (IR.VId 1, IR.TRaw IR.W64)) (IR.OCall (IR.Callee "c_foo" (IR.Foreign "c_foo") [IR.TRaw IR.W64] (IR.TRaw IR.W64)) [IR.VId 0])]
              (IR.TRet (IR.VId 1))
          ]
  assertLeft "SolJitIR must reject Foreign call" (verifyFnProfile IR.SolJitIR M.empty foreignCallFn)

  -- SolJitIR rejects OF64Bin FSqrt (must use OF64Unary FUSqrt)
  let badSqrtFn =
        IR.Fn "bad_sqrt" ["x"] IR.TF64 (IR.BId 0)
          [ IR.Block (IR.BId 0) [(IR.VId 0, IR.TF64)]
              [IR.Instr (Just (IR.VId 1, IR.TF64)) (IR.OF64Bin IR.FSqrt (IR.VId 0) (IR.VId 0))]
              (IR.TRet (IR.VId 1))
          ]
  assertLeft "SolJitIR must reject OF64Bin FSqrt" (verifyFnProfile IR.SolJitIR M.empty badSqrtFn)

  -- SolJitIR rejects type mismatch (Raw64 passed to OF64Bin)
  let badTyFn =
        IR.Fn "bad_ty" ["x"] IR.TF64 (IR.BId 0)
          [ IR.Block (IR.BId 0) [(IR.VId 0, IR.TRaw IR.W64)]
              [IR.Instr (Just (IR.VId 1, IR.TF64)) (IR.OF64Bin IR.FAdd (IR.VId 0) (IR.VId 0))]
              (IR.TRet (IR.VId 1))
          ]
  assertLeft "SolJitIR must reject Raw64 in OF64Bin" (verifyFnProfile IR.SolJitIR M.empty badTyFn)

  -- SolJitIR rejects TRetProduct
  let badProdFn =
        IR.Fn "bad_prod" ["x"] (IR.TProduct 2) (IR.BId 0)
          [ IR.Block (IR.BId 0) [(IR.VId 0, IR.TRaw IR.W64)]
              []
              (IR.TRetProduct [IR.VId 0, IR.VId 0])
          ]
  assertLeft "SolJitIR must reject TRetProduct" (verifyFnProfile IR.SolJitIR M.empty badProdFn)

  putStrLn "  [ok] profile verification"

-- ---------------------------------------------------------------------
-- 2. List schemes: map, filter, foldl + edge cases
-- ---------------------------------------------------------------------

testListSchemes :: IO ()
testListSchemes = do
  let prog :: Prog
      prog = M.fromList
        [ ("inc", (["x"], cApp2 "+" (CVar "x") (CInt 1)))
        , ("isEven", (["x"], cApp2 "==" (cApp2 "-" (CVar "x") (cApp2 "*" (cApp2 "/" (CVar "x") (CInt 2)) (CInt 2))) (CInt 0)))
        , ("add", (["acc", "x"], cApp2 "+" (CVar "acc") (CVar "x")))
        , ("fdiv2", (["x"], cApp2 "Num.div" (CVar "x") (CInt 2)))
        , ("floorDiv", (["x"], cApp2 "/" (CVar "x") (CInt 3)))
        , ("deadDivZero", (["x"], CLet "dead" (cApp2 "/" (CVar "x") (CInt 0)) (CInt 42)))
        , ("deadOverflow", (["x"], CLet "dead" (cApp2 "+" (CVar "x") (CInt 1)) (CInt 42)))
        , ("trapOnNeg", (["x"], CIf (cApp2 "<" (CVar "x") (CInt 0)) (cApp1 "error" (CStr "neg")) (CVar "x")))
        , ("firstPoison", (["x"], CLet "a" (cApp2 "+" (CVar "x") (CInt 1)) (CLet "b" (cApp2 "/" (CVar "x") (CInt 0)) (CInt 0))))
        , ("fact", (["n"], CIf (cApp2 "<=" (CVar "n") (CInt 1)) (CInt 1) (cApp2 "*" (CVar "n") (cApp1 "fact" (cApp2 "-" (CVar "n") (CInt 1))))))
        , ("mathMix", (["x"], cApp2 "+" (cApp1 "Num.floor" (cApp1 "Num.sqrt" (CVar "x"))) (cApp1 "Num.round" (cApp2 "Num.div" (CVar "x") (CInt 2)))))
        ]

  -- map inc [1, 2, 3, 4]
  (drv, irProg, _, _) <- assertRight "build map inc" (buildListProgram M.empty "drv_map" prog "map" "inc" JI JI)
  let mem0 = M.fromList [(1, mkIntBuf [1, 2, 3, 4]), (2, M.empty)]
      oc = evalSolProgram irProg drv [SVAddr 0, SVAddr 1, SVRaw64 4, SVAddr 2] 1000 mem0
  assert "map inc result" (soResult oc == Right (SVRaw64 4))
  assert "map inc fallback" (soFallback oc == SFNone)
  assert "map inc fuel" (soFuel oc == 996)
  assert "map inc output" (readIntBuf (soMem oc) 2 4 == [2, 3, 4, 5])

  -- filter isEven [1..6]
  (drvF, irProgF, _, _) <- assertRight "build filter isEven" (buildListProgram M.empty "drv_flt" prog "filter" "isEven" JI JI)
  let memF = M.fromList [(1, mkIntBuf [1, 2, 3, 4, 5, 6]), (2, M.empty)]
      ocF = evalSolProgram irProgF drvF [SVAddr 0, SVAddr 1, SVRaw64 6, SVAddr 2] 1000 memF
  assert "filter isEven count" (soResult ocF == Right (SVRaw64 3))
  assert "filter isEven output" (readIntBuf (soMem ocF) 2 3 == [2, 4, 6])

  -- foldl add 10 [1, 2, 3, 4]
  (drvL, irProgL, _, _) <- assertRight "build foldl add" (buildListProgram M.empty "drv_fld" prog "foldl" "add" JI JI)
  let memL = M.fromList [(1, mkIntBuf [1, 2, 3, 4])]
      ocL = evalSolProgram irProgL drvL [SVAddr 0, SVAddr 1, SVRaw64 4, SVRaw64 10] 1000 memL
  assert "foldl add result" (soResult ocL == Right (SVRaw64 20))
  assert "foldl add fallback" (soFallback ocL == SFNone)

  -- floored division toward -infinity: -7 / 3 == -3, -6 / 3 == -2, 7 / 3 == 2
  (drvD, irProgD, _, _) <- assertRight "build map floorDiv" (buildListProgram M.empty "drv_div" prog "map" "floorDiv" JI JI)
  let memD = M.fromList [(1, mkIntBuf [-7, -6, 7]), (2, M.empty)]
      ocD = evalSolProgram irProgD drvD [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memD
  assert "floored div output" (readIntBuf (soMem ocD) 2 3 == [-3, -2, 2])

  -- dead division by zero must still poison fuel (SFDivZero)
  (drvZ, irProgZ, _, _) <- assertRight "build deadDivZero" (buildListProgram M.empty "drv_dz" prog "map" "deadDivZero" JI JI)
  let memZ = M.fromList [(1, mkIntBuf [5]), (2, M.empty)]
      ocZ = evalSolProgram irProgZ drvZ [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memZ
  assert "dead div zero fallback" (soFallback ocZ == SFDivZero)

  -- dead overflow must still poison fuel (SFOverflow)
  (drvO, irProgO, _, _) <- assertRight "build deadOverflow" (buildListProgram M.empty "drv_ov" prog "map" "deadOverflow" JI JI)
  let memO = M.fromList [(1, mkIntBuf [maxBound]), (2, M.empty)]
      ocO = evalSolProgram irProgO drvO [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memO
  assert "dead overflow fallback" (soFallback ocO == SFOverflow)

  -- error trap inside kernel -> SFTrap
  (drvT, irProgT, _, _) <- assertRight "build trapOnNeg" (buildListProgram M.empty "drv_tr" prog "map" "trapOnNeg" JI JI)
  let memT = M.fromList [(1, mkIntBuf [1, -2, 3]), (2, M.empty)]
      ocT = evalSolProgram irProgT drvT [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memT
  assert "trap fallback" (soFallback ocT == SFTrap)

  -- first poison wins: overflow before div-by-zero => SFOverflow
  (drvP, irProgP, _, _) <- assertRight "build firstPoison" (buildListProgram M.empty "drv_fp" prog "map" "firstPoison" JI JI)
  let memP = M.fromList [(1, mkIntBuf [maxBound]), (2, M.empty)]
      ocP = evalSolProgram irProgP drvP [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memP
  assert "first poison wins" (soFallback ocP == SFOverflow)

  -- recursive helper + fuel exhaustion
  (drvR, irProgR, _, _) <- assertRight "build map fact" (buildListProgram M.empty "drv_fact" prog "map" "fact" JI JI)
  let memR = M.fromList [(1, mkIntBuf [1, 5, 6]), (2, M.empty)]
      ocR = evalSolProgram irProgR drvR [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memR
  assert "fact output" (readIntBuf (soMem ocR) 2 3 == [1, 120, 720])
  assert "fact fuel" (soFuel ocR == 1000 - (1 + 5 + 6))
  let ocRlow = evalSolProgram irProgR drvR [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 5 memR
  assert "fact out of fuel" (soFallback ocRlow == SFOutOfFuel)

  -- float primitives: Num.div, Num.sqrt, Num.floor, Num.round
  (drvM, irProgM, _, _) <- assertRight "build map mathMix" (buildListProgram M.empty "drv_math" prog "map" "mathMix" JI JI)
  let memM = M.fromList [(1, mkIntBuf [9, 5, 3]), (2, M.empty)]
      ocM = evalSolProgram irProgM drvM [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memM
  -- x=9: floor(3.0) + round(4.5 -> 4) = 7
  -- x=5: floor(2.236) + round(2.5 -> 2) = 4
  -- x=3: floor(1.732) + round(1.5 -> 2) = 3
  assert "mathMix output (banker's rounding)" (readIntBuf (soMem ocM) 2 3 == [7, 4, 3])

  -- float map output (fdiv2)
  (drvFd, irProgFd, _, retFd) <- assertRight "build map fdiv2" (buildListProgram M.empty "drv_fdiv2" prog "map" "fdiv2" JI JI)
  assert "fdiv2 returns JD" (retFd == JD)
  let memFd = M.fromList [(1, mkIntBuf [1, 2, 5]), (2, M.empty)]
      ocFd = evalSolProgram irProgFd drvFd [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memFd
  assert "fdiv2 output" (readF64Buf (soMem ocFd) 2 3 == [0.5, 1.0, 2.5])

  putStrLn "  [ok] list schemes (map, filter, foldl, overflow, div0, trap, fuel, floats)"

-- ---------------------------------------------------------------------
-- 2b. Bools, and the prims behind the prelude's %, ^ and F64.ofInt
-- ---------------------------------------------------------------------

-- Intent: a kernel that answers a Bool says so in its type (JT), which is
-- what makes the VM hand back True or False and not the Int 1; and a body
-- that mixes a Bool with a number is refused, never compiled as a number.
-- The live runs dump cases, so CI replays them on ARM64 as well.
testBoolsAndPrims :: IO ()
testBoolsAndPrims = do
  let x = CVar "x"
      true = CMk 1 1 []
      false = CMk 1 0 []
      -- the prelude's own bodies (Sol.Preamble)
      prelude =
        [ ("mod", (["a", "b"], cApp2 "-" (CVar "a") (cApp2 "*" (cApp2 "Num.floorDiv" (CVar "a") (CVar "b")) (CVar "b"))))
        , ("and", (["a", "b"], CIf (CTagEq 1 1 (CVar "a")) (CVar "b") (CIf (CTagEq 1 0 (CVar "a")) false (CErr "no match"))))
        , ("or", (["a", "b"], CIf (CTagEq 1 1 (CVar "a")) true (CIf (CTagEq 1 0 (CVar "a")) (CVar "b") (CErr "no match"))))
        , ("not", (["b"], CIf (CTagEq 1 1 (CVar "b")) false (CIf (CTagEq 1 0 (CVar "b")) true (CErr "no match"))))
        ]
      prog :: Prog
      prog = M.fromList $ prelude ++
        [ ("mod7", (["x"], cApp2 "mod" x (CInt 7)))
        , ("modNeg7", (["x"], cApp2 "mod" x (CInt (-7))))
        , ("modZero", (["x"], cApp2 "mod" x (CInt 0)))
        , ("whole", (["x"], cApp1 "Num.trunc" x))
        , ("half", (["x"], cApp2 "/" (cApp1 "F64.ofInt" x) (cApp1 "F64.ofInt" (CInt 2))))
        , ("small", (["x"], cApp2 "and" (cApp2 ">" x (CInt 2)) (cApp1 "not" (cApp2 "or" (cApp2 ">" x (CInt 5)) (cApp2 "==" x (CInt 4))))))
        , ("isSmall", (["x"], cApp2 "==" (cApp1 "small" x) true))
        , ("every", (["ok", "x"], cApp2 "and" (CVar "ok") (cApp2 "<" x (CInt 9))))
        , ("gated", (["on", "x"], CIf (CVar "on") x (CInt 0)))
        , ("pairUp", (["x"], CMk 100 2 [cApp1 "mod7" x, cApp1 "small" x]))
        -- a Bool is not a number, whichever way round
        , ("join", (["x"], CIf (cApp2 ">" x (CInt 0)) true (CInt 1)))
        , ("plus", (["x"], cApp2 "+" (cApp2 ">" x (CInt 0)) (CInt 1)))
        , ("less", (["x"], cApp2 "<" (cApp2 ">" x (CInt 0)) true))
        , ("equal", (["x"], cApp2 "==" (cApp2 ">" x (CInt 0)) (CInt 1)))
        , ("tested", (["x"], CIf x (CInt 1) (CInt 0)))
        , ("matched", (["x"], CIf (CTagEq 1 1 x) (CInt 1) (CInt 0)))
        , ("ofBool", (["x"], cApp1 "F64.ofInt" (cApp2 ">" x (CInt 0))))
        , ("floorHalf", (["x"], cApp2 "Num.floorDiv" (cApp2 "Num.div" x (CInt 2)) (CInt 1)))
        , ("adds", (["ok", "x"], x))
        , ("floor", (["x"], cApp1 "Num.floor" x))
        , ("round", (["x"], cApp1 "Num.round" x))
        ]
      ints = [-15, -14, -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 14]
      small v = v > 2 && not (v > 5 || v == 4)
      bit b = if b then 1 else 0
      evalMap name = do
        (drv, ir, _, ret) <- assertRight ("build " ++ name) (buildListProgram M.empty "drv_b" prog "map" name JI JI)
        let mem = M.fromList [(1, mkIntBuf ints), (2, M.empty)]
            oc = evalSolProgram ir drv [SVAddr 0, SVAddr 1, SVRaw64 (fromIntegral (length ints)), SVAddr 2] 1000 mem
        assert (name ++ " runs") (soFallback oc == SFNone)
        pure (ret, soMem oc)
      wants name ty want = do
        (ret, mem) <- evalMap name
        assert (name ++ " type") (ret == ty)
        assert (name ++ " output") (readIntBuf mem 2 (length ints) == map want ints)
  wants "mod7" JI (`mod` 7)
  wants "modNeg7" JI (`mod` (-7))
  wants "whole" JI id
  wants "small" JT (bit . small)
  wants "isSmall" JT (bit . small)
  (retH, memH) <- evalMap "half"
  assert "F64.ofInt promotes" (retH == JD && readF64Buf memH 2 (length ints) == map ((/ 2) . fromIntegral) ints)

  -- An Int64 cannot hold a float from 2^63 up, one below -2^63, or a NaN: the
  -- kernel must stop there, never answer the nearest Int64 (or 0) as it once did.
  let edge = 9223372036854775808 :: Double
      inRange = [1024 - edge, -2.5, -0.5, 0.5, 1.5, 2.5, 1e15 + 0.5, edge - 1024]
      outside = [edge, -edge - 2048, 1e300, 1 / 0, -1 / 0, 0 / 0]
      floats xs = map (fromIntegral . castDoubleToWord64) xs :: [Int64]
      toInts = [("floor", map floor inRange), ("round", map round inRange)] :: [(String, [Int64])]
  forM_ toInts $ \(name, want) -> do
    (drv, ir, _, ret) <- assertRight ("build " ++ name) (buildListProgram M.empty "drv_f" prog "map" name JD JI)
    let runOn xs = evalSolProgram ir drv [SVAddr 0, SVAddr 1, SVRaw64 (fromIntegral (length xs)), SVAddr 2] 1000
          (M.fromList [(1, mkF64Buf xs), (2, M.empty)])
        oc = runOn inRange
    assert (name ++ " in range") (ret == JI && soFallback oc == SFNone && readIntBuf (soMem oc) 2 (length inRange) == want)
    forM_ outside $ \v -> assert (name ++ " stops at " ++ show v) (soFallback (runOn [1.5, v]) == SFOverflow)
    -- Sol.Parallel shares a map out over the cores only when its kernel is one block
    (opt, _) <- assertRight ("simplify " ++ name) (simplifySolProgram ir)
    assert (name ++ " stays one block") (map (length . IR.fnBlocks) (M.elems (M.delete drv opt)) == [1])

  forM_ ["join", "plus", "less", "equal", "tested", "matched", "ofBool", "floorHalf"] $ \name ->
    assertLeft ("a Bool with a number: " ++ name) (buildListProgram M.empty "drv_no" prog "map" name JI JI)
  (_, _, accE, retE) <- assertRight "build foldl every" (buildListProgram M.empty "drv_e" prog "foldl" "every" JI JT)
  assert "a Bool accumulator stays a Bool" (accE == JT && retE == JT)
  assertLeft "a Bool accumulator that turns into an Int" (buildListProgram M.empty "drv_no" prog "foldl" "adds" JI JT)
  assertLeft "an Int accumulator that turns into a Bool" (buildListProgram M.empty "drv_no" prog "foldl" "every" JI JI)
  assertLeft "a filter by an Int" (buildListProgram M.empty "drv_no" prog "filter" "mod7" JI JI)
  (_, _, _, ftys) <- assertRight "build vecmapr pairUp" (buildVecMapRProgram M.empty "drv_p" prog "pairUp" True [JI] [])
  assert "a Bool field stays a Bool" (ftys == [JI, JT])

  mjc <- HJ.initJIT
  forM_ mjc $ \jc -> do
    let live name = do
          Just (addr, _, ret) <- HJ.compileScheme jc prog "map" name JI JI
          (_, out) <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter addr pf ints
          pure (ret, out)
    forM_ [("mod7", JI, (`mod` 7)), ("modNeg7", JI, (`mod` (-7))), ("small", JT, bit . small)] $ \(name, ty, want) -> do
      got <- live name
      assert ("native " ++ name) (got == (ty, map want ints))
    Just (addrZ, _, _) <- HJ.compileScheme jc prog "map" "modZero" JI JI
    stopped <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter addrZ pf [7] >> peek pf
    assert "native % by zero stops" (solClassifyFuel stopped == SFDivZero)
    Just (addrE, _, _) <- HJ.compileScheme jc prog "foldl" "every" JI JT
    forM_ toInts $ \(name, want) -> do
      Just (addr, _, _) <- HJ.compileScheme jc prog "map" name JD JI
      (_, out) <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter addr pf (floats inRange)
      assert ("native " ++ name) (out == want)
      forM_ outside $ \v -> do
        why <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter addr pf (floats [1.5, v]) >> peek pf
        assert ("native " ++ name ++ " stops at " ++ show v) (solClassifyFuel why == SFOverflow)
    held <- with (1000 :: Int64) $ \pf -> (,) <$> HJ.runFold addrE pf 1 [1, 2, 8] <*> HJ.runFold addrE pf 1 [1, 9, 2]
    assert "native Bool fold" (held == (1, 0))
    forM_ [(1, ints), (0, map (const 0) ints)] $ \(on, want) -> do
      Just (addrG, _, _) <- HJ.compileVecScheme jc prog "vecmap" "gated" True [JI] "s:i" [JT] JI
      out <- with (1000 :: Int64) $ \pf -> withArray ints $ \col -> withArray [col] $ \cols ->
        allocaArray (length ints) $ \buf -> do
          HJ.runScalarMap jc False addrG pf [on] cols (length ints) buf
          peekArray (length ints) buf
      assert "native Bool capture" (out == want)

  putStrLn "  [ok] Bools (literal, state, capture, field), %, Num.trunc, F64.ofInt, floor and round past 64 bits"

-- ---------------------------------------------------------------------
-- 3. Vec schemes: vecmap, vecfilter, vecfold, vecmapr
-- ---------------------------------------------------------------------

testVecSchemes :: IO ()
testVecSchemes = do
  let prog :: Prog
      prog = M.fromList
        [ ("scaleAdd", (["k", "p"], cApp2 "+" (cApp2 "*" (CVar "k") (CProj 0 (CVar "p"))) (CProj 1 (CVar "p"))))
        , ("gtThresh", (["t", "p"], cApp2 ">" (CProj 0 (CVar "p")) (CVar "t")))
        , ("sumField", (["acc", "p"], cApp2 "+" (CVar "acc") (CProj 1 (CVar "p"))))
        , ("stepBody", (["dt", "p"],
            CLet "x" (CProj 0 (CVar "p")) $
            CLet "v" (CProj 1 (CVar "p")) $
            CMk 100 2 [cApp2 "+" (CVar "x") (cApp2 "*" (CVar "v") (CVar "dt")), CVar "v"]))
        ]

  -- SoA input: col 0 (buf 10) = [1, 2, 3], col 1 (buf 11) = [10, 20, 30]
  -- cols** (buf 2) = [10, 11]
  -- extras (buf 1) = [3]
  -- out (buf 3)
  let badCapture name = projectBinderSigs (M.singleton name ([tF64, tInt], tInt))
  assertLeft "vecmap checked capture" (buildVecProgram (badCapture "scaleAdd") "bad" prog "vecmap" "scaleAdd" False [JI, JI] [JI] JI)
  assertLeft "vecmapr checked capture" (buildVecMapRProgram (projectBinderSigs (M.singleton "stepBody" ([tInt, tInt], tInt))) "bad" prog "stepBody" False [JD, JD] [JD])
  (drvVM, irVM, _, _) <- assertRight "build vecmap" (buildVecProgram M.empty "drv_vm" prog "vecmap" "scaleAdd" False [JI, JI] [JI] JI)
  let memVM = M.fromList
        [ (1, mkIntBuf [3])
        , (2, mkBuf [10, 11])
        , (10, mkIntBuf [1, 2, 3])
        , (11, mkIntBuf [10, 20, 30])
        , (3, M.empty)
        ]
      ocVM = evalSolProgram irVM drvVM [SVAddr 0, SVAddr 1, SVAddr 2, SVRaw64 3, SVAddr 3] 1000 memVM
  assert "vecmap result" (soResult ocVM == Right (SVRaw64 3))
  assert "vecmap output" (readIntBuf (soMem ocVM) 3 3 == [13, 26, 39])

  -- vecfilter: indices where col0 > 1 => [1, 2]
  (drvVF, irVF, _, _) <- assertRight "build vecfilter" (buildVecProgram M.empty "drv_vf" prog "vecfilter" "gtThresh" False [JI, JI] [JI] JI)
  let memVF = M.insert 1 (mkIntBuf [1]) memVM
      ocVF = evalSolProgram irVF drvVF [SVAddr 0, SVAddr 1, SVAddr 2, SVRaw64 3, SVAddr 3] 1000 memVF
  assert "vecfilter count" (soResult ocVF == Right (SVRaw64 2))
  assert "vecfilter indices" (readIntBuf (soMem ocVF) 3 2 == [1, 2])

  -- vecfold: sum of col1 with acc0 = 5.0 (JD)
  (drvVL, irVL, accVL, _) <- assertRight "build vecfold" (buildVecProgram M.empty "drv_vl" prog "vecfold" "sumField" False [JI, JD] [] JD)
  assert "vecfold accTy JD" (accVL == JD)
  let memVL = M.fromList
        [ (1, M.empty)
        , (2, mkBuf [10, 11])
        , (10, mkIntBuf [1, 2, 3])
        , (11, mkF64Buf [1.5, 2.5, 3.0])
        ]
      ocVL = evalSolProgram irVL drvVL [SVAddr 0, SVAddr 1, SVAddr 2, SVRaw64 3, SVF64 (castDoubleToWord64 5.0)] 1000 memVL
  assert "vecfold result" (soResult ocVL == Right (SVF64 (castDoubleToWord64 12.0)))

  -- vecmapr: stepBody(dt=0.5, {x, v}) -> {x + v*dt, v}
  (drvMR, irMR, tidMR, ftysMR) <- assertRight "build vecmapr" (buildVecMapRProgram M.empty "drv_mr" prog "stepBody" False [JD, JD] [JD])
  assert "vecmapr tid" (tidMR == 100)
  assert "vecmapr ftys" (ftysMR == [JD, JD])
  let memMR = M.fromList
        [ (1, mkF64Buf [0.5])
        , (2, mkBuf [10, 11])
        , (10, mkF64Buf [1.0, 2.0, 3.0])
        , (11, mkF64Buf [10.0, 20.0, 30.0])
        , (3, mkBuf [20, 21])
        , (20, M.empty)
        , (21, M.empty)
        ]
      ocMR = evalSolProgram irMR drvMR [SVAddr 0, SVAddr 1, SVAddr 2, SVRaw64 3, SVAddr 3] 1000 memMR
  assert "vecmapr result" (soResult ocMR == Right (SVRaw64 3))
  assert "vecmapr out col 0" (readF64Buf (soMem ocMR) 20 3 == [6.0, 12.0, 18.0])
  assert "vecmapr out col 1" (readF64Buf (soMem ocMR) 21 3 == [10.0, 20.0, 30.0])

  -- Replay the actual calling conventions, including mixed register classes,
  -- captured scalars and multiple result buffers, on both architectures.
  HJ.initJIT >>= mapM_ (\jc -> with (1000 :: Int64) $ \fuel -> do
    let bits = fromIntegral . castDoubleToWord64
    Just (mp, _, _) <- HJ.compileVecScheme jc prog "vecmap" "scaleAdd" False [JI, JI] "ii" [JI] JI
    Just (fl, _, _) <- HJ.compileVecScheme jc prog "vecfilter" "gtThresh" False [JI, JI] "ii" [JI] JI
    Just (fd, _, _) <- HJ.compileVecScheme jc prog "vecfold" "sumField" False [JI, JD] "id" [] JD
    Just (mr, _, _) <- HJ.compileVecMapR jc prog "stepBody" False [JD, JD] "dd" [JD]
    withArray [1,2,3] $ \xs -> do
      withArray [10,20,30] $ \ys -> withArray [xs,ys] $ \cols -> do
        mapped <- HJ.runVecMapFilter mp fuel [3] cols 3
        assert "native vecmap" (mapped == (3,[13,26,39]))
        filtered <- HJ.runVecMapFilter fl fuel [1] cols 3
        assert "native vecfilter" (filtered == (2,[1,2]))
      withArray (map bits [1.5,2.5,3]) $ \ys -> withArray [xs,ys] $ \cols -> do
        total <- HJ.runVecFold fd fuel [] cols 3 (bits 5)
        assert "native vecfold" (total == bits 12)
    withArray (map bits [1,2,3]) $ \xs -> withArray (map bits [10,20,30]) $ \ys ->
      withArray [xs,ys] $ \cols -> allocaArray 3 $ \a -> allocaArray 3 $ \b -> do
        HJ.runVecMapR mr fuel [bits 0.5] cols 3 [a,b]
        got <- mapM (peekArray 3) [a,b]
        assert "native vecmapr" (got == map (map bits) [[6,12,18],[10,20,30]]))

  putStrLn "  [ok] vec schemes (vecmap, vecfilter, vecfold, vecmapr)"

-- ---------------------------------------------------------------------
-- 4. J3: Shared SSA optimization passes under SolJitIR
-- ---------------------------------------------------------------------

countOps :: (IR.Op -> Bool) -> IR.Program -> Int
countOps p prog = length [() | fn <- M.elems prog, blk <- IR.fnBlocks fn, IR.Instr _ op <- IR.bInstrs blk, p op]

testJ3Simplify :: IO ()
testJ3Simplify = do
  let prog :: Prog
      prog = M.fromList
        [ ("isEven", (["x"], cApp2 "==" (cApp2 "-" (CVar "x") (cApp2 "*" (cApp2 "/" (CVar "x") (CInt 2)) (CInt 2))) (CInt 0)))
        , ("constExpr", (["x"], cApp2 "+" (CVar "x") (cApp2 "+" (CInt 1) (cApp2 "*" (CInt 2) (CInt 3)))))
        , ("cseExpr", (["x"], CLet "a" (cApp2 "/" (CVar "x") (CInt 4)) (CLet "b" (cApp2 "/" (CVar "x") (CInt 4)) (cApp2 "+" (CVar "a") (CVar "b")))))
        , ("deadDivZero", (["x"], CLet "dead" (cApp2 "/" (CVar "x") (CInt 0)) (CInt 42)))
        , ("deadConstOverflow", (["x"], CLet "dead" (cApp2 "+" (CInt (toInteger (maxBound :: Int64))) (CInt 1)) (CVar "x")))
        , ("firstPoison", (["x"], CLet "a" (cApp2 "+" (CVar "x") (CInt 1)) (CLet "b" (cApp2 "/" (CVar "x") (CInt 0)) (CInt 0))))
        , ("branchCmp", (["x"], CIf (cApp2 "<" (CVar "x") (CInt 10)) (cApp2 "+" (CVar "x") (CInt 0)) (cApp2 "*" (CVar "x") (CInt 1))))
        ]

  -- 1. isEven: / 2, * 2, - all discharged to OSolArithU, driver i+1 discharged
  (drvE, irE, _, _) <- assertRight "build filter isEven" (buildListProgram M.empty "drv_even" prog "filter" "isEven" JI JI)
  (irEOpt, _) <- assertRight "simplify filter isEven" (simplifySolProgram irE)
  _ <- assertRight "verify simplified isEven" (verifyProgramProfile IR.SolJitIR irEOpt)
  let checkedBefore = countOps (\case IR.OSolArith {} -> True; _ -> False) irE
      checkedAfter = countOps (\case IR.OSolArith {} -> True; _ -> False) irEOpt
      uncheckedAfter = countOps (\case IR.OSolArithU {} -> True; _ -> False) irEOpt
  assert "isEven discharges checked ops" (checkedAfter < checkedBefore && uncheckedAfter >= 4)
  let memE = M.fromList [(1, mkIntBuf [-5, -4, 0, 3, 8, minBound]), (2, M.empty)]
      ocE1 = evalSolProgram irE drvE [SVAddr 0, SVAddr 1, SVRaw64 6, SVAddr 2] 1000 memE
      ocE2 = evalSolProgram irEOpt drvE [SVAddr 0, SVAddr 1, SVRaw64 6, SVAddr 2] 1000 memE
  assert "isEven semantic parity" (ocE1 == ocE2)

  -- 2. constant folding (1 + 2 * 3 -> 7)
  (drvC, irC, _, _) <- assertRight "build constExpr" (buildListProgram M.empty "drv_c" prog "map" "constExpr" JI JI)
  (irCOpt, removedC) <- assertRight "simplify constExpr" (simplifySolProgram irC)
  assert "constExpr reduces ops" (sum (M.elems removedC) > 0)
  let memC = M.fromList [(1, mkIntBuf [10, 20, -5]), (2, M.empty)]
  assert "constExpr parity" (evalSolProgram irC drvC [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memC == evalSolProgram irCOpt drvC [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memC)

  -- 3. CSE on discharged pure ops (two x / 4 -> one)
  (drvS, irS, _, _) <- assertRight "build cseExpr" (buildListProgram M.empty "drv_s" prog "map" "cseExpr" JI JI)
  (irSOpt, _) <- assertRight "simplify cseExpr" (simplifySolProgram irS)
  assert "cseExpr shares x/4" (countOps (\case IR.OSolArithU IR.Div _ _ -> True; _ -> False) irSOpt == 1)
  let memS = M.fromList [(1, mkIntBuf [-9, 0, 16]), (2, M.empty)]
  assert "cseExpr parity" (evalSolProgram irS drvS [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memS == evalSolProgram irSOpt drvS [SVAddr 0, SVAddr 1, SVRaw64 3, SVAddr 2] 1000 memS)

  -- 4. dead division by zero MUST NOT be dropped
  (drvDZ, irDZ, _, _) <- assertRight "build deadDivZero" (buildListProgram M.empty "drv_dz2" prog "map" "deadDivZero" JI JI)
  (irDZOpt, _) <- assertRight "simplify deadDivZero" (simplifySolProgram irDZ)
  let memDZ = M.fromList [(1, mkIntBuf [5]), (2, M.empty)]
      ocDZ1 = evalSolProgram irDZ drvDZ [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memDZ
      ocDZ2 = evalSolProgram irDZOpt drvDZ [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memDZ
  assert "deadDivZero preserved" (ocDZ1 == ocDZ2 && soFallback ocDZ2 == SFDivZero)

  -- 5. dead constant overflow (maxBound + 1) MUST NOT be folded or dropped
  (drvCO, irCO, _, _) <- assertRight "build deadConstOverflow" (buildListProgram M.empty "drv_co" prog "map" "deadConstOverflow" JI JI)
  (irCOOpt, _) <- assertRight "simplify deadConstOverflow" (simplifySolProgram irCO)
  let memCO = M.fromList [(1, mkIntBuf [7]), (2, M.empty)]
      ocCO1 = evalSolProgram irCO drvCO [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memCO
      ocCO2 = evalSolProgram irCOOpt drvCO [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memCO
  assert "deadConstOverflow preserved" (ocCO1 == ocCO2 && soFallback ocCO2 == SFOverflow)

  -- 6. first-poison-wins ordering preserved
  (drvFP, irFP, _, _) <- assertRight "build firstPoison" (buildListProgram M.empty "drv_fp2" prog "map" "firstPoison" JI JI)
  (irFPOpt, _) <- assertRight "simplify firstPoison" (simplifySolProgram irFP)
  let memFP = M.fromList [(1, mkIntBuf [maxBound]), (2, M.empty)]
      ocFP1 = evalSolProgram irFP drvFP [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memFP
      ocFP2 = evalSolProgram irFPOpt drvFP [SVAddr 0, SVAddr 1, SVRaw64 1, SVAddr 2] 1000 memFP
  assert "firstPoison parity" (ocFP1 == ocFP2 && soFallback ocFP2 == SFOverflow)

  -- 7. OPredOfRaw64 (ORaw64OfPred p) folded + x + 0 / x * 1 folded
  (drvB, irB, _, _) <- assertRight "build branchCmp" (buildListProgram M.empty "drv_b" prog "map" "branchCmp" JI JI)
  (irBOpt, _) <- assertRight "simplify branchCmp" (simplifySolProgram irB)
  assert "branchCmp folds OPredOfRaw64" (countOps (\case IR.OPredOfRaw64 {} -> True; _ -> False) irBOpt == 0)
  let memB = M.fromList [(1, mkIntBuf [5, 15]), (2, M.empty)]
  assert "branchCmp parity" (evalSolProgram irB drvB [SVAddr 0, SVAddr 1, SVRaw64 2, SVAddr 2] 1000 memB == evalSolProgram irBOpt drvB [SVAddr 0, SVAddr 1, SVRaw64 2, SVAddr 2] 1000 memB)

  putStrLn "  [ok] J3 shared SSA optimization passes"

-- ---------------------------------------------------------------------
-- 5. J4 (A64 + X64 assembly, spill stress, live native execution) & J1
-- ---------------------------------------------------------------------

testJ4AndJ1 :: IO ()
testJ4AndJ1 = do
  -- Build a spill-stress kernel: 12 live locals across a recursive helper call
  let mkSpillBody =
        foldr
          (\(i, v) acc -> CLet v (cApp2 "+" (CVar "x") (CInt i)) acc)
          (CLet "h" (cApp1 "bump" (CVar "x"))
            (foldl (\a v -> cApp2 "+" a (CVar v)) (CVar "h") ["a" ++ show i | i <- [(1 :: Int) .. 12]]))
          [(fromIntegral i, "a" ++ show i) | i <- [(1 :: Int) .. 12]]
      prog :: Prog
      prog = M.fromList
        [ ("bump", (["y"], cApp2 "+" (cApp2 "*" (CVar "y") (CInt 2)) (CInt 1)))
        , ("round32", (["x"], CApp (CVar "F32.ofF64") (CVar "x")))
        , ("spillSum", (["x"], mkSpillBody))
        , ("half", (["x"], cApp2 "/" (CVar "x") (CInt 2)))
        , ("vary", (["x"], cApp2 "/" (CInt 3000) (CVar "x")))
        , ("divNeg1", (["x"], cApp2 "/" (CVar "x") (CInt (-1))))
        , ("divZero", (["x"], cApp2 "/" (CVar "x") (CInt 0)))
        , ("trapNeg", (["x"], CIf (cApp2 "<" (CVar "x") (CInt 0)) (cApp1 "error" (CStr "neg")) (CVar "x")))
        ]

  (drvF, irF, _, _) <- assertRight "build round32" (buildListProgram M.empty "drv_f32" prog "map" "round32" JD JD)
  (irFOpt, _) <- assertRight "simplify round32" (simplifySolProgram irF)
  forM_ [SolA64,SolX64] $ \target -> do
    code <- assertRight "assemble round32" (assembleSolProgram target drvF irFOpt)
    assert "round32 emits native instructions" (not (null code))

  -- Verify both A64 and X64 assemble cleanly for spill-stress + edge-case kernels
  (drvS, irS, _, _) <- assertRight "build spillSum" (buildListProgram M.empty "drv_spill" prog "map" "spillSum" JI JI)
  (irSOpt, _) <- assertRight "simplify spillSum" (simplifySolProgram irS)
  bsA64 <- assertRight "assemble A64 spillSum" (assembleSolProgram SolA64 drvS irSOpt)
  bsX64 <- assertRight "assemble X64 spillSum" (assembleSolProgram SolX64 drvS irSOpt)
  assert "A64 spillSum non-empty" (not (null bsA64) && length bsA64 `mod` 4 == 0)
  assert "X64 spillSum non-empty" (not (null bsX64))

  -- Live native execution via HandJIT (defaults to shared SSA)
  mjc <- HJ.initJIT
  case mjc of
    Nothing -> putStrLn "  [skip] live native execution (no host JIT)"
    Just jc -> do
      let doubleBits = fromIntegral . castDoubleToWord64
      Just (roundPtr,_,_) <- HJ.compileScheme jc prog "map" "round32" JD JD
      rounded <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter roundPtr pf
        (map doubleBits [16777217,16777219,-16777217,-0.0])
      assert "native binary32 ties and signed zero"
        (rounded == (4,map doubleBits [16777216,16777220,-16777216,-0.0]))
      -- Exercise both division encodings. CI replays the generated foreign
      -- machine code against these same Haskell-checked results via hjrun.
      let signed = [minBound, -401, -400, -3, -1, 0, 1, 2, 3, 400, maxBound]
          ds = [-401, -400, -7, -2, -1, 1, 2, 7, 400, 401, 4294967295]
      mismatched <- HJ.withBinderSigs (projectBinderSigs (M.singleton "half" ([tInt], tF64))) jc
      refused <- HJ.compileScheme mismatched prog "map" "half" JI JI
      assert "checked mismatch declines before installation" (refused == Nothing)
      forM_ [("half", signed, map (`div` 2) signed), ("vary", ds, map (3000 `div`) ds)] $ \(name, inputs, expected) -> do
        Just (ptr, _, _) <- HJ.compileScheme jc prog "map" name JI JI
        (count, got) <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter ptr pf inputs
        assert (name ++ " signed floor division") (count == fromIntegral (length inputs) && got == expected)

      -- Changing evidence must not hit the already compiled half kernel.
      changed <- HJ.withBinderSigs (projectBinderSigs (M.singleton "half" ([tF64], tInt))) jc
      stale <- HJ.compileScheme changed prog "map" "half" JI JI
      assert "fresh program cannot reuse stale native address" (stale == Nothing)

      -- 1. spillSum live vs evaluator
      Just (addr, _, _) <- HJ.compileScheme jc prog "map" "spillSum" JI JI
      let xs = [0, 1, -5, 100]
          memS = M.fromList [(1, mkIntBuf xs), (2, M.empty)]
          ocRef = evalSolProgram irSOpt drvS [SVAddr 0, SVAddr 1, SVRaw64 4, SVAddr 2] 1000 memS
      (k, out, fLeft) <- with (1000 :: Int64) $ \pf -> do
        (k', out') <- HJ.runMapFilter addr pf xs
        fl <- peek pf
        pure (k', out', fl)
      assert "native spillSum count" (k == 4)
      assert "native spillSum output matches evalSolProgram" (out == readIntBuf (soMem ocRef) 2 4)
      assert "native spillSum fuel matches evalSolProgram" (fLeft == soFuel ocRef)

      -- 2. minBound / -1 overflow poison
      Just (addrO, _, _) <- HJ.compileScheme jc prog "map" "divNeg1" JI JI
      fOvf <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter addrO pf [minBound] >> peek pf
      assert "native minBound / -1 triggers SFOverflow" (solClassifyFuel fOvf == SFOverflow)

      -- 3. div-by-zero poison
      Just (addrZ, _, _) <- HJ.compileScheme jc prog "map" "divZero" JI JI
      fDz <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter addrZ pf [7] >> peek pf
      assert "native divZero triggers SFDivZero" (solClassifyFuel fDz == SFDivZero)

      -- 4. trap poison
      Just (addrT, _, _) <- HJ.compileScheme jc prog "map" "trapNeg" JI JI
      fTr <- with (1000 :: Int64) $ \pf -> HJ.runMapFilter addrT pf [1, -3, 2] >> peek pf
      assert "native trapNeg triggers SFTrap" (solClassifyFuel fTr == SFTrap)

  -- J1: crossCheckBinderSigs agrees on matching checked types, flags mismatches
  let checkedGood = M.fromList [("bump", ([tInt], tInt)), ("isPos", ([tInt], tBool)), ("scale", ([tF64], tF64))]
      inferredGood = M.fromList [(("bump", [JI]), JI), (("isPos", [JI]), JT), (("scale", [JD]), JD)]
      inferredBad = M.fromList [(("bump", [JI]), JD)]
      boolAsInt = M.fromList [(("isPos", [JI]), JI)]
  assert "J1 crossCheck accepts matching sigs" (null (crossCheckBinderSigs (projectBinderSigs checkedGood) inferredGood))
  assert "J1 crossCheck flags mismatch" (not (null (crossCheckBinderSigs (projectBinderSigs checkedGood) inferredBad)))
  assert "J1 crossCheck tells a Bool from an Int" (not (null (crossCheckBinderSigs (projectBinderSigs checkedGood) boolAsInt)))

  putStrLn "  [ok] J4 A64/X64 codegen, spill stress, live execution & J1 binder cross-check"

testMetal :: IO ()
testMetal = do
  let x = CVar "x"
      kernel body = do
        let prog = M.singleton "f" (["x"], body)
        (_,ir,_,_) <- assertRight "build scalar map" (buildVecProgram M.empty "drv" prog "vecmap" "f" True [JI] [] JI)
        pure (Metal.lowerMap (ir M.! "drv_f"))
  Just k <- kernel (cApp2 "/" x (CInt 7))
  assert "division and row cost" (Metal.work k == 8 && Metal.bytesPerRow k == 16)
  let pick = Metal.chooseMetal k 1048576
      warm = Metal.Samples [1,1,1] [] 0
  assert "no cold probe" (not (pick Metal.emptySamples))
  assert "no small map" (not (Metal.chooseMetal k 4096 warm))
  assert "probe large map" (pick warm)
  assert "fast device with outlier" (pick (Metal.Samples [1,1,1] [1,100,1] 0))
  assert "slow device" (not (pick (Metal.Samples [1,1,1] [8,8,8] 0)))
  assert "cooldown" (not (pick (Metal.Samples [1,1,1] [] 1)))
  forM_ [cApp2 "+" x (CInt 2147483648), cApp2 "Num.div" x (CInt 2),
         CIf (cApp2 "<" x (CInt 0)) (CInt 0) x] $ \body -> do
    result <- kernel body
    assert "unsupported Metal map" (result == Nothing)
  putStrLn "  [ok] Metal eligibility, cost and adaptive selection"

main :: IO ()
main = do
  putStrLn "SharedJitIR:"
  testProfileVerification
  testListSchemes
  testBoolsAndPrims
  testVecSchemes
  testMetal
  let lanes = Par.lanesFor 10
  assert "small vector stays serial" (lanes 1 3 8192 == 1)
  assert "vector crosses to two then ten" (lanes 1 3 32768 == 2 && lanes 1 3 262144 == 10)
  assert "dense vector crosses earlier" (lanes 1 88 4096 == 2)
  assert "list conversion raises threshold" (lanes 0 88 4096 == 1 && lanes 0 88 65536 > 1)
  assert "cheap list stays serial" (lanes 0 3 1048576 == 1)
  assert "explicit runtime budget" (Par.lanesFor 1 1 88 1048576 == 1)
  testJ3Simplify
  testJ4AndJ1
  putStrLn "All SharedJitIR tests passed."
