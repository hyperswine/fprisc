-- Intent: Regression suite for unary minus, automatic Unit discard, and prelude
-- bounded range iteration (docs/2026-12-02-SURFACE-ERGONOMICS-IMPACT-ANALYSIS.md),
-- and for names that begin with `_`.
module Main (main) where

import Control.Monad (unless)
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Diagnostic.Syntax as Diagnostic
import FPRISC
import Frontend.Normalize (mergePreludeParts)
import Home (preludeParts)
import Frontend.Linearity (buildLinInfo, lcheck, liOwners, liSigs)
import Infer (aotProf, builtinLinShapes, inferTopsInterfaces)
import Safety (checkActorSafety, safetyDiagnostics)
import Struct (expandStructs, sigTable, structTable)
import System.Directory (createDirectoryIfMissing, removeDirectoryRecursive)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath ((</>))
import System.Process (readProcessWithExitCode)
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
      li = li0 {liSigs = M.unions [M.fromList linSigs, liSigs li0, builtinLinShapes (liOwners li0)]}
      lerrs = lcheck li expanded
      preludeNames = S.fromList [n | TBind n _ _ _ <- preludeTops]
      -- As the compiler calls it (Compile.hs, checkSafetyPhase): the prelude is part of
      -- the actor protocol, which may use the raw handles. Without that, a correct
      -- program is blamed for the prelude's own handleOwn and handleBox.
      saferrs = map Diagnostic.renderLegacyDiagnostic (safetyDiagnostics (checkActorSafety preludeNames S.empty preludeNames expanded notes))
   in (serrs ++ terrs, lerrs, saferrs)

sameAst :: String -> String -> String -> IO ()
sameAst label a b =
  assert label (show (parseSrc a) == show (parseSrc b))

main :: IO ()
main = do
  preludeSrcs <- mapM readFile =<< preludeParts "core/prelude.fpr"
  let preludeTops = mergePreludeParts (map parseSrc preludeSrcs)

  -- 0. A name may begin with one `_` (audit N4). It is a name like any other, and
  -- what follows the mark says which kind; alone, `_` is still the wildcard. Each
  -- text is read with the first letter of `zz`, `ZZ` and `q1` written as `_`, and
  -- must give the same tree (the same length, since some names hold an offset).
  let swap text = case text of
        'z' : 'z' : r -> "_z" ++ swap r
        'Z' : 'Z' : r -> "_Z" ++ swap r
        'q' : '1' : r -> "_1" ++ swap r
        c : r -> c : swap r
        [] -> []
      marked label src = assert ("marked names: " ++ label) (show (parseSrc (swap src)) == swap (show (parseSrc src)))
      refusedWith label needle src = assert label (either ((needle `isInfixOf`) . errorBundlePretty) (const False) (parse program "test" src))
      parameters src = [length ps | TBind _ ps _ _ <- parseSrc src]
  marked "a function and its signature" "zzgo : Int -> Int.\nzzgo zzn = zzn + 1."
  marked "a digit after the mark" "q1 = 2.\nf x = x + q1."
  marked "types and constructors" "ZZTree = Type (ZZLeaf | ZZNode Int).\nf : ZZTree -> Int.\nf t = case t of ZZLeaf -> 0 | ZZNode n -> n."
  marked "records and fields" "ZZRow = Record {zzid : Int}.\nf r = r.zzid + (g r).zzid.\nmk x = {zzid = x}.\ng {zzid} = @ZZRow.zzid."
  marked "modules" "ZZM = use \"m\".\nzzm = use \"n\".\nf : ZZM.ZZTree -> zzm.ZZTree.\nf x = ZZM.zzgo (zzm.zzgo x) (ZZM.ZZNode x)."
  marked "an operator in backquotes" "f x y = x `zzplus` y."
  marked "a block and a pattern's names" "main = zza = 1; (zzb, _) = g zza; case zzb of Some zzc as zzd -> zzc | _ -> 2."
  assert "f _x takes one parameter, f _ x two" (parameters "f _x = 1.\ng _ x = 1." == [1, 2])
  refusedWith "two marks are refused" "unexpected" "__x = 1."
  refusedWith "a number is not two names" "without `_` between its digits" "x = 1_000."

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
        , "  i32x = I32.truncN 7; i64x = I64.truncN 9;"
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

  let (teLinStmt, leLinStmt, _) = checkProgram preludeTops "main = Vector.Lin.new Unit; 0."
  assert "bare linear statement is rejected" (not (null teLinStmt) || not (null leLinStmt))

  let (_, leSeqLin, _) = checkProgram preludeTops "dropSeq : Vector 1 Int -> Int.\ndropSeq v = v >> 0."
  assert "(>>) discarding a linear value is rejected" (not (null leSeqLin))

  -- 4. Bounded range iteration: totality, linear accumulators, linear capture rejection
  let rangeOkSrc = unlines
        [ "sumVec n ="
        , "  v = Int.fold (fn acc i -> Vector.Lin.push (i * 2) acc) (Vector.Lin.new Unit) n;"
        , "  (len, v2) = Vector.Lin.len v;"
        , "  Vector.Lin.free v2;"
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
        [ "badCap : Vector 1 Int -> Int."
        , "badCap v = Int.fold (fn acc i -> (Vector.Lin.free v; acc + i)) 0 3."
        ]
  let (_, leBadCap, _) = checkProgram preludeTops badCapSrc
  assert "Int.fold rejects callback capturing a linear Vector" (not (null leBadCap))

  -- 5. Richer patterns (docs/2026-12-02-PATTERNS-AND-ENUMS-DESIGN.md): or-patterns, contextual as-patterns, when guards, irrefutable fn patterns
  let parseFails src = case parse program "test" src of Left _ -> True; Right _ -> False
      typeOrExhaustErrs src = let (te, _, _) = checkProgram preludeTops src in te

  assert "or-pattern with mismatched variable bindings is refused" $
    parseFails "f x = case x of Some a | None -> a."
  assert "refutable fn (Ok x) -> is refused" $
    parseFails "f = fn (Ok x) -> x."
  assert "or-pattern in fn parameter is refused" $
    parseFails "f = fn (True | False) -> 1."
  assert "redundant or-pattern (Red | Red) is refused by Exhaust" $
    not (null (typeOrExhaustErrs "Color = Type (Red | Green | Blue).\nf c = case c of Red | Red -> 1 | Green -> 2 | Blue -> 3."))
  assert "non-exhaustive or-pattern (Red | Green) is refused by Exhaust" $
    not (null (typeOrExhaustErrs "Color = Type (Red | Green | Blue).\nf c = case c of Red | Green -> 1."))
  assert "guarded-only case arm does not count as covering in Exhaust" $
    not (null (typeOrExhaustErrs "f n = case n of k when k > 0 -> k | 0 -> 0."))

  let badLinAsSrc = unlines
        [ "badLinAs : Vector 1 Int -> Int."
        , "badLinAs v = case v of x as y -> (Vector.Lin.free x; Vector.Lin.free y; 0)."
        ]
  let (_, leBadLinAs, _) = checkProgram preludeTops badLinAsSrc
  assert "as-pattern on linear value rejects using both whole and inner" (not (null leBadLinAs))

  let patParityDefs =
        [ "UnitKind = Type (Wing | Scout | Interdictor | Tank | Infantry)."
        , "Dir = Type (Left | Right | Up | Down)."
        , "Ev = Type (Key Dir | Quit)."
        , "Pair = Type (PairA Int Int | PairB Int Int)."
        , "airWing (Wing | Scout | Interdictor) = True."
        , "airWing _ = False."
        , "evCode ev = case ev of Key (Left | Right) -> 1 | Key (Up | Down) -> 2 | Quit -> 0."
        , "pairVal p = case p of PairA x y | PairB y x -> x * 10 + y."
        , "absVal n = case n of k when k > 0 -> k | 0 -> 0 | k -> -k."
        , "optClamp m = case m of Some n when n > 10 -> 10 | Some n -> n | None -> 0."
        , "headAndAll xs = case xs of h :: _ as all -> (h, all) | Nil -> (0, Nil)."
        , "nestedAs m = case m of Some (h :: _ as all) -> (h, all) | Some Nil -> (0, Nil) | None -> (0, Nil)."
        , "asIdentCompat as bs = (fn as -> as + bs) as."
        , "runPatChecks _ ="
        , "  a = airWing Scout; b = airWing Tank;"
        , "  c = evCode (Key Right) * 10 + evCode (Key Up);"
        , "  d = pairVal (PairA 2 3) * 100 + pairVal (PairB 3 2);"
        , "  e = absVal 5 * 100 + absVal 0 * 10 + absVal (-7);"
        , "  f = optClamp (Some 25) * 100 + optClamp (Some 4) * 10 + optClamp None;"
        , "  (h1, l1) = headAndAll [9, 8];"
        , "  (h2, l2) = nestedAs (Some [7, 6]);"
        , "  g = (fn (x, y) -> x + y) (11, 22);"
        , "  h = (fn {x, y} -> x * y) {x = 3, y = 4};"
        , "  k = asIdentCompat 5 6;"
        , "  print \"{a}|{b}|{c}|{d}|{e}|{f}|{h1}|{l1}|{h2}|{l2}|{g}|{h}|{k}\"."
        ]
  let tmpDir = "/tmp/fprisc-patterns-test"
  createDirectoryIfMissing True tmpDir
  writeFile (tmpDir </> "pat.fpr") (unlines (patParityDefs ++ ["main = runPatChecks Unit."]))
  writeFile (tmpDir </> "pat.sol") (unlines (patParityDefs ++ ["> runPatChecks Unit."]))
  (ecB, outB, errB) <- readProcessWithExitCode "./fpr" ["build", tmpDir </> "pat.fpr", "-o", tmpDir </> "pat"] ""
  assert ("native build succeeds for richer patterns: " ++ outB ++ errB) (ecB == ExitSuccess)
  (ecN, outN, errN) <- readProcessWithExitCode (tmpDir </> "pat") [] ""
  assert ("native binary runs for richer patterns: " ++ outN ++ errN) (ecN == ExitSuccess)
  (ecS, outS, errS) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "pat.sol"] ""
  assert ("sol runs for richer patterns: " ++ outS ++ errS) (ecS == ExitSuccess)
  assert ("native == sol output for richer patterns: native=" ++ show outN ++ " sol=" ++ show outS) (outN == outS)
  assert ("richer patterns expected output verified: " ++ show outN)
    ("True|False|12|2323|507|1040|9|[9, 8]|7|[7, 6]|33|12|11" `isInfixOf` outN)
  removeDirectoryRecursive tmpDir

  -- 6. Payload-free enums: declaration-order < <= > >= and Enum.* builtins (Native == Sol parity)
  assert "payload-bearing ADT rejects (<)" $
    not (null (typeOrExhaustErrs "Msg = Type (Ping Int | Quit).\nf a b = a < b.\ng = f (Ping 1) Quit."))
  assert "payload-bearing ADT rejects Enum.toInt" $
    not (null (typeOrExhaustErrs "Msg = Type (Ping Int | Quit).\nf = Enum.toInt Quit."))

  let enumParityDefs =
        [ "Color = Type (Red | Green | Blue)."
        , "allColors : List Color."
        , "allColors = Enum.all."
        , "colorFrom : Int -> Option Color."
        , "colorFrom i = Enum.ofInt i."
        , "runEnumChecks _ ="
        , "  o1 = Red < Green and Green < Blue and Red <= Red and Blue >= Green and Blue > Red;"
        , "  o2 = not (Blue < Red) and not (Green > Blue);"
        , "  i0 = Enum.toInt Red; i2 = Enum.toInt Blue;"
        , "  cnt = Enum.count Red;"
        , "  s1 = Enum.succ Red; s2 = Enum.succ Blue;"
        , "  p1 = Enum.pred Red; p2 = Enum.pred Blue;"
        , "  f1 = colorFrom 1; f2 = colorFrom 9;"
        , "  print \"{o1}|{o2}|{i0}|{i2}|{cnt}|{allColors}|{s1}|{s2}|{p1}|{p2}|{f1}|{f2}\"."
        ]
  let enumDir = "/tmp/fprisc-enums-test"
  createDirectoryIfMissing True enumDir
  writeFile (enumDir </> "enum.fpr") (unlines (enumParityDefs ++ ["main = runEnumChecks Unit."]))
  writeFile (enumDir </> "enum.sol") (unlines (enumParityDefs ++ ["> runEnumChecks Unit."]))
  (ecEB, outEB, errEB) <- readProcessWithExitCode "./fpr" ["build", enumDir </> "enum.fpr", "-o", enumDir </> "enum"] ""
  assert ("native build succeeds for payload-free enums: " ++ outEB ++ errEB) (ecEB == ExitSuccess)
  (ecEN, outEN, errEN) <- readProcessWithExitCode (enumDir </> "enum") [] ""
  assert ("native binary runs for payload-free enums: " ++ outEN ++ errEN) (ecEN == ExitSuccess)
  (ecES, outES, errES) <- readProcessWithExitCode "./fpr" ["sol", enumDir </> "enum.sol"] ""
  assert ("sol runs for payload-free enums: " ++ outES ++ errES) (ecES == ExitSuccess)
  assert ("native == sol output for payload-free enums: native=" ++ show outEN ++ " sol=" ++ show outES) (outEN == outES)
  assert ("payload-free enum expected output verified: " ++ show outEN)
    ("True|True|0|2|3|[Red, Green, Blue]|Some Green|None|None|Some Green|Some Green|None" `isInfixOf` outEN)
  removeDirectoryRecursive enumDir

  putStrLn "SurfaceErgonomics: all cases passed"
