-- The cycle analysis behind `fpr wcet` (docs/2026-12-12-FPR-WCET.md): the
-- manifest reader, the refresh rule, the loop counts and the longest path,
-- on listings written here. tests/sol-checks/wcet.sol covers the command,
-- and tests/wcet/board.sol compares its bounds with the board model.
module Main (main) where

import Control.Monad (forM_, unless)
import Data.Either (isLeft)
import Data.List (isInfixOf, isPrefixOf, tails)
import qualified Data.Map.Strict as M
import Wcet.Facts
import Wcet.Image
import qualified Wcet.Json as J
import Wcet.Target

check :: String -> Bool -> IO ()
check label yes = unless yes (error ("wcet: " ++ label))

main :: IO ()
main = do
  slow <- readFile "tests/wcet/manifests/rv32imac-27mhz.json"
  fast <- readFile "tests/wcet/manifests/rv32imac-54mhz.json"
  json
  target <- either error pure (readTarget fast)
  target27 <- either error pure (readTarget slow)
  manifest fast
  prices target
  refresh [target, target27]
  loopCounts
  facts
  paths target
  putStrLn "wcet analysis: PASS"

json :: IO ()
json = do
  forM_ ["", "{", "[1,]", "{\"a\":1,\"a\":2}", "{} {}", "01", "1.", "\"\\x\"", "nul"] $ \s -> check ("refuses " ++ show s) (isLeft (J.parse s))
  check "reads an exact decimal" ((J.parse "18.518519" >>= J.rational) == Right (18518519 / 1000000))
  check "an unknown key is refused" (either ("b" `isInfixOf`) (const False) (() <$ (J.parse "{\"a\":1,\"b\":2}" >>= J.fields ["a"])))

-- Each change is one a wrong or newer generator could make.
manifest :: String -> IO ()
manifest src = forM_ changes $ \(what, old, new) -> do
  check (what ++ ": the manifest has " ++ show old) (old `isInfixOf` src)
  check (what ++ " is refused") (isLeft (readTarget (replace old new src)))
  where
    changes =
      [ ("another schema", "\"schema_version\": 1", "\"schema_version\": 2"),
        ("an unknown key", "\"schema_version\": 1", "\"schema_version\": 1, \"warmup\": 3"),
        ("a pipeline", "\"pipelined\": false", "\"pipelined\": true"),
        ("a second bus master", "\"bus_masters\": 1", "\"bus_masters\": 2"),
        ("a row off the formula", "\"aligned_32\": 11", "\"aligned_32\": 10"),
        ("another formula", "+ retire\"", "+ retire + 1\""),
        ("a stall as long as the interval", "\"max_stall_cycles\": 10", "\"max_stall_cycles\": 540"),
        ("another refresh rule", "N + max_stall_cycles - 1", "N"),
        ("a clock that is not the period's", "\"clock_hz\": 54000000", "\"clock_hz\": 27000000") ]

replace :: String -> String -> String -> String
replace old new s = case [i | (i, t) <- zip [0 ..] (tails s), old `isPrefixOf` t] of
  i : _ -> take i s ++ new ++ drop (i + length old) s
  [] -> s

prices :: Target -> IO ()
prices t = do
  let ram = 0x80000000
  check "an aligned addi from SDRAM" (priceAt t ram 4 "addi" == Right (Price 11 1))
  check "an addi across two words" (priceAt t (ram + 2) 4 "addi" == Right (Price 19 2))
  check "a compressed addi" (priceAt t (ram + 2) 2 "c.addi" == Right (Price 11 1))
  check "a load costs its dearest region" (priceAt t ram 4 "lw" == Right (Price 19 2))
  check "a store conditional costs its success" (fmap prCycles (priceAt t ram 4 "sc.w") >= fmap prCycles (priceAt t ram 4 "sw"))
  check "an instruction with no price" (isLeft (priceAt t ram 4 "fadd.s"))
  check "code outside every region" (isLeft (priceAt t 0x20000000 4 "addi"))
  check "code in a region that is not executable" (isLeft (priceAt t 0x10000000 4 "addi"))

-- The fixed point against a search for the least T, and the line above it.
refresh :: [Target] -> IO ()
refresh ts = forM_ ts $ \t -> do
  Refresh interval stall <- maybe (error "no refresh") pure (tgRefresh t)
  let inWindow n = (n + stall - 1 + interval - 1) `div` interval
      least c n = head [x | x <- [c ..], x == c + min n (inWindow x) * stall]
  forM_ ([0 .. 40] ++ [250 .. 290] ++ [520 .. 560] ++ [5000, 5037 .. 6000]) $ \c -> forM_ [0, 1, 2, 7, c] $ \n ->
    check ("refresh at " ++ show (c, n)) (refreshed t (Price c n) == least c n)
  forM_ [(0, 1), (100, 265), (417, 426), (3000, 17)] $ \(a, b) -> do
    let (a', b') = refreshedLine t a b
    forM_ [0 .. 300] $ \k -> check "the line is above every point" (refreshed t (Price (a + b * k) (a + b * k)) <= a' + b' * k)

-- The count against the worst run the measure allows: a call is made only
-- at or above the floor and lowers the measure by at least the step.
loopCounts :: IO ()
loopCounts = forM_ [(s, f) | s <- [1 .. 4], f <- [-3 .. 3]] $ \(s, f) -> forM_ [-6 .. 30] $ \m -> do
  let worst x = if x < f then 0 else table !! fromInteger (x - f) :: Integer
      table = [1 + maximum [worst (x - d) | d <- [s .. s + 2]] | x <- [f ..]]
  check ("turns at " ++ show (s, f, m)) (iterations (LoopMeasure [("n", 1)] 0 s f Nothing) m == worst m)

facts :: IO ()
facts = do
  let one = plain {ffParameters = [Parameter "n" (Just "Int"), Parameter "xs" Nothing], ffMeasure = Just (LoopMeasure [("n", -2)] 5 3 (-1) (Just 99)),
                   ffRare = [Rare ".La" IntNotSmall "x", Rare ".Lb" IntNotSmallOrZero "y", Rare ".Lc" (EqNotSmall [0, 2]) "z"], ffSmallCalls = ["m"], ffBigLiteral = True}
  check "facts round trip" (readFacts (renderFacts (Facts [one, plain])) == Right (Facts [one, plain]))
  check "no functions" (readFacts (renderFacts (Facts [])) == Right (Facts []))

plain :: FunctionFacts
plain = FunctionFacts "f" "f" True [Parameter "n" (Just "Int")] (Just "Int") False Nothing [] [] [] False

-- ---- listings -------------------------------------------------------------

-- Instructions of 4 bytes from 0x80000000, each with the symbols at it.
image :: [([String], String)] -> Image
image code = either error id (readImage (unlines (zipWith row [0 ..] code)) (unlines [entry i n | (i, (ns, _)) <- zip [0 ..] code, n <- ns]))
  where
    row i (_, text) = let (m, rest) = break (== ' ') text in place i ++ ":\t00000000          \t" ++ m ++ "\t" ++ drop 1 rest
    entry i n = "  1: " ++ place i ++ "  0 NOTYPE LOCAL DEFAULT 1 " ++ n

place :: Int -> String
place i = "800000" ++ [digits !! (i * 4 `div` 16), digits !! (i * 4 `mod` 16)] where digits = "0123456789abcdef"

-- where instruction i is, as a branch names it
to :: Int -> String
to i = place i ++ " <x>"

paths :: Target -> IO ()
paths t = do
  let run fs code = boundOf t (image code) (Facts fs) 0x80000000
      cost = fmap (fmap (prCycles . once) . bnLine)
      straight fs code = cost (run fs code)
      reason want r = either (want `isInfixOf`) (const False) r
      ret = ([], "jalr x0,0(x1)")
      i = ([], "addi x10,x10,1")
      add = either error prCycles (priceAt t 0x80000000 4 "addi")
      jump = either error prCycles (priceAt t 0x80000000 4 "jal")
      branch = either error prCycles (priceAt t 0x80000000 4 "beq")
      f = (["f"], "addi x10,x10,1")
  check "straight line" (straight [] [f, i, ret] == Right (Just (2 * add + jump)))
  check "the dearer arm" (straight [] [f, ([], "beq x10,x0," ++ to 4), i, i, ret] == Right (Just (3 * add + branch + jump)))
  check "a call and its callee" (straight [] [f, ([], "jal x1," ++ to 3), ret, (["g"], "addi x10,x10,1"), ret] == Right (Just (2 * add + 3 * jump)))
  check "a tail call" (straight [] [f, ([], "jal x0," ++ to 2), (["g"], "addi x10,x10,1"), ret] == Right (Just (2 * add + 2 * jump)))
  check "a far call" (straight [] [f, ([], "auipc x1,0x0"), ([], "jalr x1,12(x1)"), ret, (["g"], "addi x10,x10,1"), ret] == Right (Just (3 * add + 3 * jump)))
  -- something else jumps between the two halves of the pair
  check "half a far call" (reason "indirect" (run [] [f, ([], "beq x10,x0," ++ to 3), ([], "auipc x1,0x0"), ([], "jalr x1,12(x1)"), ret, (["g"], "addi x10,x10,1"), ret]))
  check "an indirect jump" (reason "indirect" (run [] [f, ([], "jalr x0,0(x5)")]))
  check "an indirect call" (reason "indirect" (run [] [f, ([], "jalr x1,0(x5)"), ret]))
  check "a link register that is not ra" (reason "indirect" (run [] [f, ([], "jal x5," ++ to 0), ret]))
  check "recursion" (reason "recursion through f" (run [] [f, ([], "jal x1," ++ to 0), ret]))
  check "recursion by tail call" (reason "recursion" (run [] [f, ([], "jal x1," ++ to 3), ret, (["g"], "jal x0," ++ to 0)]))
  check "an unpriced instruction" (reason "fadd.s" (run [] [f, ([], "fadd.s f0,f0,f0"), ret]))
  check "running off the code" (reason "not code" (run [] [f]))

  -- loops: h at instruction 1, one addi and the back branch each turn
  let body = [f, ([".Lh"], "addi x10,x10,-1"), ([], "bne x10,x0," ++ to 1), ret]
      measured most = plain {ffSelfLoop = [".Lh"], ffMeasure = Just (LoopMeasure [("n", 1)] 0 1 1 most)}
      line fs = fmap (fmap (\(Line a b) -> (prCycles a, prCycles b)) . bnLine) (run fs body)
  check "a loop nobody measured" (reason "no verified measure" (run [] body))
  check "a measure with no loop label" (reason "no verified measure" (run [(measured Nothing) {ffSelfLoop = []}] body))
  check "a symbolic count" (line [measured Nothing] == Right (Just (2 * add + branch + jump, add + branch)))
  check "a known count" (line [measured (Just 5)] == Right (Just (2 * add + branch + jump + 5 * (add + branch), 0)))
  check "a label the loop shares with another place"
    (reason "no verified measure" (run [measured (Just 5)] [f, ([".Lh", ".Lother"], "addi x10,x10,-1"), ([], "bne x10,x0," ++ to 1), ret]))
  check "a loop inside the measured one" (reason "no verified measure"
    (run [measured (Just 5)] [f, ([".Lh"], "addi x10,x10,-1"), ([], "addi x11,x11,-1"), ([], "bne x11,x0," ++ to 2), ([], "bne x10,x0," ++ to 1), ret]))
  check "a loop with two ways in" (reason "more than one entry"
    (run [measured (Just 5)] [(["f"], "beq x10,x0," ++ to 2), ([".Lh"], "addi x10,x10,-1"), ([], "bne x10,x0," ++ to 1), ret]))
  check "a loop with no way out" (reason "no exit" (run [measured (Just 5)] [f, ([".Lh"], "jal x0," ++ to 1)]))
  check "a caller of a symbolic bound" (reason "depends on its argument"
    (run [(measured Nothing) {ffName = "g", ffSymbol = "g"}] [f, ([], "jal x1," ++ to 3), ret, (["g"], "addi x10,x10,1"), ([".Lh"], "addi x10,x10,-1"), ([], "bne x10,x0," ++ to 4), ret]))

  -- paths left out: 1 branches to the rare block at 4, which calls `slow` at 7
  let rareAt l target' = [f, ([], "beq x10,x0," ++ to 4), i, ret, ([l], "addi x11,x0,1"), ([], "jal x1," ++ to target'), ret, (["slow"], "jal x0," ++ to 7), (["other"], "addi x10,x10,1"), ret]
      rare cause = plain {ffRare = [Rare ".Lr" cause "slow"]}
      assumed = fmap (M.keys . bnAssumes)
      fastOnly = Right (Just (2 * add + branch + jump))
  check "a slow path is left out by name" (cost (run [rare IntNotSmall] (rareAt ".Lr" 7)) == fastOnly && assumed (run [rare IntNotSmall] (rareAt ".Lr" 7)) == Right [SmallInts])
  -- Builtin refuses a divisor it does not prove nonzero, so that trap needs no assumption
  check "a division's slow path is only the wide one" (assumed (run [rare IntNotSmallOrZero] (rareAt ".Lr" 7)) == Right [SmallInts])
  check "a label that calls something else is priced" (assumed (run [rare IntNotSmall] (rareAt ".Lr" 8)) == Right [])
  check "without the fact it is priced" (reason "recursion" (run [] (rareAt ".Lr" 7)))
  check "== on parameters that are Ints" (assumed (run [rare (EqNotSmall [0])] (rareAt ".Lr" 7)) == Right [SmallInts])
  check "== on a parameter that is not" (isLeft (run [(rare (EqNotSmall [0])) {ffParameters = [Parameter "n" Nothing]}] (rareAt ".Lr" 7)))
  check "a big literal takes the slow path" (reason "literal" (run [(rare IntNotSmall) {ffBigLiteral = True}] (rareAt ".Lr" 7)))

  -- the runtime's own slow path, and a caller that proved it away
  let exact = [f, ([], "jal x1," ++ to 3), ret, (["fpr_prim_fn__x2a"], "beq x10,x0," ++ to 5), ret, ([], "jal x0," ++ to 6), (["bi_mul.part.0"], "jal x1," ++ to 6)]
  check "the big-integer routine" (assumed (run [] exact) == Right [SmallInts])
  check "a multiplication proved small" (assumed (run [plain {ffSmallCalls = ["fpr_prim_fn__x2a"]}] exact) == Right [])

  -- traps
  let trap = [f, ([], "beq x10,x0," ++ to 3), ret, ([], "addi x10,x0,7"), ([], "jal x1," ++ to 6), ret, (["fpr_panic"], "jal x0," ++ to 6)]
  check "a trap is not a path" (cost (run [] trap) == Right (Just (add + branch + jump)) && assumed (run [] trap) == Right [NoTrap])
  let zeroDivisor = [f, ([], "beq x10,x0," ++ to 3), ret, ([], "jal x1," ++ to 4), (["fpr_div_zero_kernel"], "jal x0," ++ to 4)]
  check "a zero divisor is not reachable" (assumed (run [] zeroDivisor) == Right [])
  check "a function that always traps" (fmap bnLine (run [] [f, ([], "jal x1," ++ to 2), (["fpr_panic"], "addi x10,x10,1")]) == Right Nothing)
