-- Regression suite for unary minus, automatic Unit discard, and prelude
-- bounded range iteration (docs/2026-12-02-SURFACE-ERGONOMICS-IMPACT-ANALYSIS.md).
module Main (main) where

import Control.Monad (unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import FPRISC
import Frontend.Linearity (buildLinInfo, lcheck, liLinTys, liSigs)
import Infer (aotProf, builtinLinShapes, inferTopsInterfaces)
import Safety (safetyCheck)
import Struct (expandStructs, sigTable, structTable)
import System.Exit (exitFailure)
import Text.Megaparsec (errorBundlePretty, parse)

assert :: String -> Bool -> IO ()
assert label ok = do
  unless ok $ do
    putStrLn ("FAIL: " ++ label)
    exitFailure
  putStrLn ("OK:   " ++ label)

parseSrc :: String -> [STop]
parseSrc src = case parse program "test" src of
  Left err -> error ("parse failed:\n" ++ errorBundlePretty err)
  Right tops -> stripPosTops tops

checkProgram :: [STop] -> String -> ([String], [String], [String])
checkProgram preludeTops src =
  let userTops = parseSrc src
      merged = preludeTops ++ userTops
      sigs = sigTable merged
      (serrs, expanded) = expandStructs sigs merged
      structs = structTable merged
      (terrs, notes, _, linSigs, _, _) = inferTopsInterfaces aotProf sigs structs expanded
      li0 = buildLinInfo expanded
      li = li0 {liSigs = M.unions [M.fromList linSigs, liSigs li0, builtinLinShapes (liLinTys li0)]}
      lerrs = lcheck li expanded
      preludeNames = S.fromList [n | TBind n _ _ _ <- preludeTops]
      (saferrs, _) = safetyCheck preludeNames expanded notes
   in (serrs ++ terrs, lerrs, saferrs)

sameAst :: String -> String -> String -> IO ()
sameAst label a b =
  assert label (show (parseSrc a) == show (parseSrc b))

main :: IO ()
main = do
  preludeSrc <- readFile "core/prelude.fpr"
  let preludeTops = parseSrc preludeSrc

  -- 1. Unary minus precedence & backward compatibility
  sameAst "unary minus looser than application (-f x == -(f x))"
    "main = -f x."
    "main = -(f x)."
  sameAst "juxtaposition subtraction (a -b == a - b)"
    "main = a -b."
    "main = a - b."
  sameAst "unary minus on RHS of mul (a * -b == a * (-b))"
    "main = a * -b."
    "main = a * (-b)."
  sameAst "unary minus looser than power (-x ^ 2 == -(x ^ 2))"
    "main = -x ^ 2."
    "main = -(x ^ 2)."
  sameAst "unary minus on RHS of power (2 ^ -x == 2 ^ (-x))"
    "main = 2 ^ -x."
    "main = 2 ^ (-x)."
  sameAst "double unary minus (--x == -(-x))"
    "main = --x."
    "main = -(-x)."
  assert "tight negative literal in argument position (f -1)" $
    case parseSrc "main = f -1." of
      [TBind "main" [] [] (SApp (SVar "f") (SInt (-1)))] -> True
      _ -> False
  assert "minInt literal still parses via negLit" $
    case parseSrc "main = -4611686018427387904." of
      [TBind "main" [] [] (SInt (-4611686018427387904))] -> True
      _ -> False

  -- 2. Unary minus types, structs, sigs, and measures
  let unaryOkSrc = unlines
        [ "V2 = Type (V2 Int Int)."
        , "V2Ops = Struct { neg = fn p -> case p of V2 x y -> V2 (-x) (-y) }."
        , "countUp : (x : Int | measure (-x)) -> Int ."
        , "countUp x = if x >= 0 then 0 else 1 + countUp (x + 1)."
        , "main ="
        , "  x = 5; fx = 2.5; f32x = 1.5f;"
        , "  i32x = I32.trunc 7; i64x = I64.trunc 9;"
        , "  a = -x + -(x + 1) + --x;"
        , "  b = -fx; c = -f32x; d = -i32x; e = -i64x;"
        , "  V2 vx vy = -(V2 4 (-6));"
        , "  m = countUp (-4);"
        , "  print \"{a} {b} {c} {d} {e} {vx} {vy} {m}\";"
        , "  0."
        ]
  let (te1, le1, se1) = checkProgram preludeTops unaryOkSrc
  assert "unary minus across Int/F64/F32/I32/I64/struct/measure checks cleanly"
    (null te1 && null le1 && null se1)

  let (teBadNeg, _, _) = checkProgram preludeTops "main = -\"hi\"."
  assert "unary minus on String is rejected" (not (null teBadNeg))

  -- 3. Automatic Unit discard: parsing, backward compat, typing, linearity
  let unitOkSrc = unlines
        [ "f c ="
        , "  _ = case c of True -> Unit | False -> error \"nope\";"
        , "  x = if c then 1 else 2;"
        , "  print \"{x}\";"
        , "  y = (print \"in-parens\"; x + 1);"
        , "  if c then print \"in-then\"; y else y."
        ]
  let (te2, le2, se2) = checkProgram preludeTops unitOkSrc
  assert "bare Unit statements + backward-compatible case/if bindings check cleanly"
    (null te2 && null le2 && null se2)

  let (teNonUnit, _, _) = checkProgram preludeTops "main = 1 + 2; 0."
  assert "bare non-Unit statement is rejected" (not (null teNonUnit))

  let (teLinStmt, leLinStmt, _) = checkProgram preludeTops "main = Vec.new Unit; 0."
  assert "bare linear statement is rejected" (not (null teLinStmt) || not (null leLinStmt))

  let (_, leSeqLin, _) = checkProgram preludeTops "dropSeq : Vector Int -> Int.\ndropSeq v = v >> 0."
  assert "(>>) discarding a linear value is rejected" (not (null leSeqLin))

  -- 4. Bounded range iteration: totality, linear accumulators, linear capture rejection
  let rangeOkSrc = unlines
        [ "sumVec n ="
        , "  v = Int.fold (fn acc i -> Vec.push (i * 2) acc) (Vec.new Unit) n;"
        , "  (len, v2) = Vec.len v;"
        , "  Vec.free v2;"
        , "  len."
        , "main ="
        , "  a = Int.fold (fn acc i -> acc + i) 0 10;"
        , "  b = Int.foldRange (fn acc i -> acc + i) 0 (-3) 4;"
        , "  c = Int.times 4 (fn x -> x * 2) 1;"
        , "  d = sumVec 5;"
        , "  Int.forRange 0 3 (fn i -> print \"{i}\");"
        , "  print \"{a} {b} {c} {d}\";"
        , "  0."
        ]
  let (te3, le3, se3) = checkProgram preludeTops rangeOkSrc
  assert "Int.fold/foldRange/times/forRange + linear Vector acc are safe and linear"
    (null te3 && null le3 && null se3)

  let badCapSrc = unlines
        [ "badCap : Vector Int -> Int."
        , "badCap v = Int.fold (fn acc i -> (Vec.free v; acc + i)) 0 3."
        ]
  let (_, leBadCap, _) = checkProgram preludeTops badCapSrc
  assert "Int.fold rejects callback capturing a linear Vector" (not (null leBadCap))

  putStrLn "SurfaceErgonomics: all cases passed"
