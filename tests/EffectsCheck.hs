-- Intent: Unit tests of Effects, in numbered groups of small programs. `checkEffects`
-- has to find what each function does (its effects, coeffects and purity) and refuse
-- the program where a signature, a handler or a `with` says otherwise; `expectMsgs`
-- looks for the words a user would be given. The groups follow the order in which the
-- rules were added, and a review's bugs have a group of their own (40).
module Main (main) where

import Compiler.Compile.Support (impureViewPrimitives)
import Control.Exception (bracket, evaluate)
import Control.Monad (forM_, unless, when)
import Data.List (intercalate, isInfixOf, isPrefixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Diagnostic.Syntax (Diagnostic (..), DiagnosticCode (EffectError), diagnosticBody)
import Effects (EffectContract (..), EffectEnv (..), EffectResult (..), checkEffects, checkEffectsIn, checkEffectsTrusting, defaultEffectEnv, formatEffectsReport, ioEffect, ioLabels, solPrimitiveClasses, solPrimitiveLabels)
import Frontend.Parser (programWith)
import Frontend.Syntax (MutClass (..), STop (..), Ty (..))
import GHC.IO.Encoding (setLocaleEncoding, utf8)
import Modules (LoadResult (..), hashAST, loadProgram)
import qualified Sol.Lang as SolLang
import qualified Sol.Main as SolMain
import System.Directory (getTemporaryDirectory, createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getCurrentDirectory, removeDirectoryRecursive)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath (takeExtension, (</>))
import System.Process (CreateProcess (env), proc, readProcess, readCreateProcessWithExitCode, readProcessWithExitCode)
import System.Timeout (timeout)
import Text.Megaparsec (errorBundlePretty, parse)

-- These programs are about the named-effects surface, so they are parsed
-- and written with the `effects` feature on (the gate itself is group 45).
parseTops :: String -> IO [STop]
parseTops src = case parse (programWith ["effects"]) "<test>" src of
  Left e -> putStrLn ("PARSE FAIL:\n" ++ errorBundlePretty e) >> exitFailure
  Right ts -> pure ts

-- An .fpr file gets the profile line on its first line, before the text, so
-- the line numbers a test expects do not move. A .sol file opts in the same
-- way, with the features Sol had by default before the 8 Dec goal amendment
-- §1.2 (`effects` and `capabilities`).
writeSource :: FilePath -> String -> IO ()
writeSource path src
  | declares = writeFile path src
  | takeExtension path == ".fpr" = writeFile path ("profile base, effects. " ++ src)
  | takeExtension path == ".sol" = writeFile path ("profile sol, effects, capabilities. " ++ src)
  | otherwise = writeFile path src
  where
    declares = any (`isPrefixOf` src) ["profile ", "unsafe "]

expect :: String -> Bool -> IO ()
expect label ok =
  unless ok $ do
    putStrLn ("FAIL: " ++ label)
    exitFailure

expectMsgs :: String -> [Diagnostic] -> [String] -> IO ()
expectMsgs label ds needles = do
  let bodies = map diagnosticBody ds
  expect (label ++ " (expected EffectError code)") (all ((== EffectError) . diagnosticCode) ds)
  mapM_
    ( \needle ->
        expect
          (label ++ " (expected substring '" ++ needle ++ "', got: " ++ show bodies ++ ")")
          (any (needle `isInfixOf`) bodies)
    )
    needles

main :: IO ()
main = bracket scratch removeDirectoryRecursive runChecks
  where
    scratch = do
      root <- getTemporaryDirectory
      path <- readProcess "mktemp" ["-d", root </> "fprisc-effects-check.XXXXXXXX"] ""
      pure (takeWhile (/= '\n') path)

runChecks :: FilePath -> IO ()
runChecks tmpDir = do
  -- Compiler diagnostics on the child pipes are UTF-8, including under LC_ALL=C.
  setLocaleEncoding utf8
  -- 1. Parsing coeffect, effect, and trailing signature clauses
  t1 <-
    parseTops $
      unlines
        [ "BuildConfig = Coeffect Int.",
          "MainDB = Coeffect String.",
          "Process = Effect { run : String -> Int, query : String -> String }.",
          "Marker = Effect {}.",
          "deploy : Int -> Int | coeffect BuildConfig, MainDB | effect Process, Marker.",
          "deploy x = x.",
          "optimise : Int -> Int | pure.",
          "optimise x = x + 1."
        ]
  let r1 = checkEffects impureViewPrimitives t1
  expect "valid coeffect/effect/pure program passes" (null (effectDiagnostics r1))
  expect "parsed 2 coeffects" (M.size (effectDeclaredCoeffects r1) == 2)
  expect "parsed 2 effects" (M.size (effectDeclaredEffects r1) == 2)
  expect
    "deploy contract parsed"
    ( M.lookup "deploy" (effectContractsMap r1)
        == Just (EffectContract (S.fromList ["BuildConfig", "MainDB"]) (S.fromList ["Process", "Marker"]) False True False False S.empty)
    )
  expect
    "optimise contract parsed"
    ( M.lookup "optimise" (effectContractsMap r1)
        == Just (EffectContract S.empty S.empty True True False False S.empty)
    )

  -- 2. Combining effect/coeffect/pure with preconditions and resource bounds
  t2 <-
    parseTops $
      unlines
        [ "Cfg = Coeffect Int.",
          "f : (n : Int | n > 0) -> Int | work f <= 10 | pure.",
          "f n = n + 1.",
          "g : Int -> Int | coeffect Cfg | alloc g <= 0.",
          "g x = f x."
        ]
  expect "signature clauses combine with preconditions and bounds" (null (effectDiagnostics (checkEffects impureViewPrimitives t2)))

  -- 3. Backward compatibility: local/fn names `effect`, `coeffect`, `pure` still parse,
  --    and unchanged signatures keep identical AST hashes.
  t3 <-
    parseTops $
      unlines
        [ "effect x = x + 1.",
          "coeffect y = y + 2.",
          "pure z = effect z + coeffect z."
        ]
  expect "existing identifiers named effect/coeffect/pure still parse" (length t3 == 3)
  tHashA <- parseTops "f : Int -> Int.\nf x = x.\n"
  tHashB <- parseTops "f : Int -> Int.\nf x = x.\n"
  expect "unchanged signature hash deterministic" (hashAST tHashA == hashAST tHashB)

  -- 4. Declaration errors: duplicates, collisions, duplicate operations
  t4 <-
    parseTops $
      unlines
        [ "Cfg = Coeffect Int.",
          "Cfg = Coeffect String.",
          "Proc = Effect { run : Int -> Int, run : String -> Int }.",
          "Proc = Effect { stop : Int -> Int }.",
          "Cfg = Effect { ping : Int -> Int }."
        ]
  let d4 = effectDiagnostics (checkEffects impureViewPrimitives t4)
  expectMsgs
    "declaration diagnostics"
    d4
    [ "duplicate coeffect declaration 'Cfg'",
      "duplicate effect declaration 'Proc'",
      "declared as both a coeffect and an effect",
      "duplicate operation 'run'"
    ]

  -- 5. Signature errors: unknown, misclassified, | pure conflict
  t5 <-
    parseTops $
      unlines
        [ "Cfg = Coeffect Int.",
          "Proc = Effect { run : Int -> Int }.",
          "a : Int -> Int | coeffect MissingCfg | effect MissingEff.",
          "a x = x.",
          "b : Int -> Int | coeffect Proc | effect Cfg.",
          "b x = x.",
          "c : Int -> Int | pure | effect Proc.",
          "c x = x."
        ]
  let d5 = effectDiagnostics (checkEffects impureViewPrimitives t5)
  expectMsgs
    "signature clause diagnostics"
    d5
    [ "I can't find a coeffect `MissingCfg`.",
      "I can't find an effect `MissingEff`.",
      "'Proc' is an effect, not a coeffect",
      "'Cfg' is a coeffect, not an effect",
      "cannot declare both '| pure' and coeffect/effect clauses"
    ]

  -- 6. Transitive checking & anti-laundering through unchecked helpers
  t6 <-
    parseTops $
      unlines
        [ "Cfg = Coeffect Int.",
          "Proc = Effect { run : Int -> Int }.",
          "leaf : Int -> Int | effect Proc.",
          "leaf x = x.",
          "uncheckedHelper x = leaf x.",
          "callerMissing : Int -> Int | coeffect Cfg.",
          "callerMissing x = uncheckedHelper x.",
          "callerOk : Int -> Int | coeffect Cfg | effect Proc.",
          "callerOk x = uncheckedHelper x.",
          "handledCaller x = handle Proc.run n -> n in { leaf x }."
        ]
  let d6 = effectDiagnostics (checkEffects impureViewPrimitives t6)
  expectMsgs "anti-laundering witness" d6 ["in callerMissing:", "missing effect 'Proc'", "required by 'leaf' via 'uncheckedHelper'"]
  expect "handledCaller satisfies Proc locally" (not (any ("handledCaller" `isInfixOf`) (map diagnosticBody d6)))

  -- 7. Conservative | pure checking (direct, transitive, shadowing, mutual recursion)
  t7 <-
    parseTops $
      unlines
        [ "Cfg = Coeffect Int.",
          "usesCfg : Int -> Int | coeffect Cfg.",
          "usesCfg x = x.",
          "impureHelper x = print x.",
          "pureBadPrim : Int -> Unit | pure.",
          "pureBadPrim x = print x.",
          "pureBadTrans : Int -> Unit | pure.",
          "pureBadTrans x = impureHelper x.",
          "pureBadCoeffect : Int -> Int | pure.",
          "pureBadCoeffect x = usesCfg x.",
          "pureShadowOk : Int -> Int | pure.",
          "pureShadowOk print = print + 1.",
          "cycA x = cycB x.",
          "cycB x = cycA x + usesCfg x.",
          "pureBadCycle : Int -> Int | pure.",
          "pureBadCycle x = cycA x."
        ]
  let d7 = effectDiagnostics (checkEffects impureViewPrimitives t7)
  expectMsgs
    "pure checking diagnostics"
    d7
    [ "in pureBadPrim: function declared '| pure' cannot call impure primitive 'print'",
      "in pureBadTrans: function declared '| pure' cannot reach impure primitive 'print' via 'impureHelper'",
      "in pureBadCoeffect: function declared '| pure' cannot require coeffect 'Cfg' (required by 'usesCfg')",
      "in pureBadCycle: function declared '| pure' cannot require coeffect 'Cfg' (required by 'usesCfg' via 'cycA')"
    ]
  expect "shadowed parameter print is not flagged" (not (any ("pureShadowOk" `isInfixOf`) (map diagnosticBody d7)))

  -- 8. Module-qualified identity in native Modules.loadProgram
  writeSource
    (tmpDir </> "ModA.fpr")
    ( unlines
        [ "Config = Coeffect Int.",
          "Log = Effect { write : String -> Unit }.",
          "work : Int -> Int | coeffect Config | effect Log.",
          "work x = x + 1."
        ]
    )
  writeSource
    (tmpDir </> "ModB.fpr")
    ( unlines
        [ "Config = Coeffect String."
        ]
    )
  let rootOkSrc =
        unlines
          [ "A = use \"ModA\".",
            "B = use \"ModB\".",
            "runOk : Int -> Int | coeffect A.Config | effect A.Log.",
            "runOk x = A.work x.",
            "runWrongMod : Int -> Int | coeffect B.Config | effect A.Log.",
            "runWrongMod x = A.work x."
          ]
  rootTops <- parseTops rootOkSrc
  loaded <- loadProgram [] (tmpDir </> "Main.fpr") rootTops
  case loaded of
    Left err -> putStrLn ("FAIL: loadProgram failed: " ++ err) >> exitFailure
    Right lr -> do
      let dMod = effectDiagnostics (checkEffects impureViewPrimitives (lrTops lr))
      expect "only runWrongMod fails across distinct module Configs" (length dMod == 1)
      expectMsgs "module-qualified coeffect identity" dMod ["in runWrongMod:", "missing coeffect 'Config' (required by 'work'); the 'Config' in scope here is another module's"]

  -- 9. Sol module renaming/qualification preserves coeffect/effect identities
  solModTops <- parseTops "Cfg = Coeffect Int.\neffect Log { write : Int -> Int }.\nf : Int -> Int | coeffect Cfg | effect Log.\nf x = x.\n"
  let rn = M.fromList [(n, "m." ++ n) | n <- SolLang.topNames solModTops]
      renamed = SolLang.renameTops rn solModTops
  expect "Sol renameTops preserves valid qualified contracts" (null (effectDiagnostics (checkEffects impureViewPrimitives renamed)))

  -- 10. End-to-end check with ./fpr check (native) and ./fpr sol (Sol)
  writeSource
    (tmpDir </> "native_ok.fpr")
    ( unlines
        [ "Cfg = Coeffect Int.",
          "add1 : Int -> Int | pure.",
          "add1 x = x + 1.",
          "main = add1 41."
        ]
    )
  (ec1, out1, err1) <- readProcessWithExitCode "./fpr" ["check", tmpDir </> "native_ok.fpr"] ""
  expect ("native ./fpr check passes valid pure program: " ++ out1 ++ err1) (ec1 == ExitSuccess)

  writeSource
    (tmpDir </> "native_bad.fpr")
    ( unlines
        [ "badPure : String -> Unit | pure.",
          "badPure s = print s.",
          "main = badPure \"hi\"."
        ]
    )
  (ec2, out2, err2) <- readProcessWithExitCode "./fpr" ["check", tmpDir </> "native_bad.fpr"] ""
  expect "native ./fpr check rejects impure | pure program" (ec2 /= ExitSuccess)
  expect ("native error mentions EFFECTS: " ++ out2 ++ err2) ("=== EFFECTS: ERRORS ===" `isInfixOf` (out2 ++ err2))

  writeSource
    (tmpDir </> "sol_bad.sol")
    ( unlines
        [ "badPure : String -> Unit | pure.",
          "badPure s = print s.",
          "> badPure \"hi\"."
        ]
    )
  (ec3, out3, err3) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_bad.sol"] ""
  expect "sol rejects impure | pure program" (ec3 /= ExitSuccess)
  expect ("sol error mentions EFFECTS: " ++ out3 ++ err3) ("=== EFFECTS: ERRORS ===" `isInfixOf` (out3 ++ err3))

  writeSource
    (tmpDir </> "sol_ok.sol")
    ( unlines
        [ "Cfg = Coeffect Int.",
          "Process = Effect { run : String -> Int }.",
          "double : Int -> Int | pure.",
          "double x = x + x.",
          "step : Int -> Int | coeffect Cfg | effect Process.",
          "step x = double x.",
          "> with 10 as Cfg in { handle Process.run s -> 0 in { step 21 } }."
        ]
    )
  (ec4, out4, err4) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_ok.sol"] ""
  expect ("sol accepts valid effect/coeffect/pure program: " ++ out4 ++ err4) (ec4 == ExitSuccess)

  -- 11. Milestone 2 static checking: `get`, `with`, local discharge, unsatisfied coeffect
  t11 <-
    parseTops $
      unlines
        [ "Cfg = Coeffect Int.",
          "readCfg : Int -> Int | coeffect Cfg.",
          "readCfg x = x + get Cfg.",
          "badGet : Int -> Int | effect IO.",
          "badGet x = get Cfg + x.",
          "badCall : Int -> Int | effect IO.",
          "badCall x = readCfg x.",
          "goodPure : Int -> Int | pure.",
          "goodPure x = with 10 as Cfg in { readCfg x }.",
          "badUnknown x = with 1 as NoSuch in { x }."
        ]
  let d11 = effectDiagnostics (checkEffects impureViewPrimitives t11)
  expectMsgs
    "Milestone 2 static checking"
    d11
    [ "in badGet: coeffect 'Cfg' is not in scope",
      "in badCall: missing coeffect 'Cfg' (required by 'readCfg')",
      "in badUnknown: I can't find a coeffect `NoSuch`."
    ]
  expect "goodPure locally satisfies Cfg via with" (not (any ("goodPure" `isInfixOf`) (map diagnosticBody d11)))

  -- 12. Milestone 2 end-to-end Sol runtime: immutable `with`/`get`, distinct same-type
  --     coeffects, nested shadowing, and unused-coeffect type checking
  writeSource
    (tmpDir </> "sol_coeffects.sol")
    ( unlines
        [ "ScaleA = Coeffect Int.",
          "ScaleB = Coeffect Int.",
          "applyA : Int -> Int | coeffect ScaleA.",
          "applyA x = x * get ScaleA.",
          "combine : Int -> Int | coeffect ScaleA, ScaleB.",
          "combine x = applyA x + get ScaleB.",
          "> print (with 3 as ScaleA in { with 5 as ScaleB in { a = combine 10; b = with 10 as ScaleA in { combine 10 }; a * 1000 + b } })."
        ]
    )
  (ec12, out12, err12) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_coeffects.sol"] ""
  expect ("sol coeffects runtime passes: " ++ out12 ++ err12) (ec12 == ExitSuccess)
  expect ("sol coeffects output == 35105, got: " ++ show out12) ("35105" `isInfixOf` out12)

  writeSource
    (tmpDir </> "sol_wrong_ty.sol")
    ( unlines
        [ "ScaleA = Coeffect Int.",
          "> with \"oops\" as ScaleA in { 1 }."
        ]
    )
  (ec12b, out12b, err12b) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_wrong_ty.sol"] ""
  expect ("sol rejects wrong coeffect type even when unused: " ++ out12b ++ err12b) (ec12b /= ExitSuccess)

  -- 13. Milestone 2 managed providers: acquire -> body -> release, failed acquire skips
  --     body, nested failed inner acquire still releases outer resource
  writeSource
    (tmpDir </> "sol_managed.sol")
    ( unlines
        [ "ResA = Coeffect Int.",
          "ResB = Coeffect Int.",
          "mkProv label val ok =",
          "  { acquire = fn _ -> (print \"acq:{label}\"; if ok then Ok val else Err \"fail:{label}\"),",
          "    release = fn v -> (print \"rel:{label}:{v}\"; Ok Unit) }.",
          "useBoth : Unit -> Int | coeffect ResA, ResB.",
          "useBoth _ = get ResA + get ResB.",
          "> r1 = with managed (mkProv \"A\" 10 True) as ResA in { with managed (mkProv \"B\" 32 True) as ResB in { useBoth Unit } }; print r1.",
          "> r2 = with managed (mkProv \"Outer\" 7 True) as ResA in { with managed (mkProv \"Inner\" 9 False) as ResB in { print \"BODY_SHOULD_NOT_RUN\"; useBoth Unit } }; print r2."
        ]
    )
  (ec13, out13, err13) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_managed.sol"] ""
  expect ("sol managed providers runtime passes: " ++ out13 ++ err13) (ec13 == ExitSuccess)
  expect
    ("managed lifecycle order verified, got: " ++ show out13)
    ( "acq:A" `isInfixOf` out13
        && "acq:B" `isInfixOf` out13
        && "rel:B:32" `isInfixOf` out13
        && "rel:A:10" `isInfixOf` out13
        && "acq:Outer" `isInfixOf` out13
        && "acq:Inner" `isInfixOf` out13
        && "rel:Outer:7" `isInfixOf` out13
        && not ("BODY_SHOULD_NOT_RUN" `isInfixOf` out13)
        && not ("rel:Inner" `isInfixOf` out13)
    )

  -- 14. Milestone 2 native FP-RISC (`./fpr build` + run native binary)
  writeSource
    (tmpDir </> "native_coeffects.fpr")
    ( unlines
        [ "ScaleA = Coeffect Int.",
          "ScaleB = Coeffect Int.",
          "applyA : Int -> Int | coeffect ScaleA.",
          "applyA x = x * get ScaleA.",
          "combine : Int -> Int | coeffect ScaleA, ScaleB.",
          "combine x = applyA x + get ScaleB.",
          "main = with 3 as ScaleA in { with 5 as ScaleB in { a = combine 10; b = with 10 as ScaleA in { combine 10 }; print (str (a * 1000 + b)) } }."
        ]
    )
  (ec14b, out14b, err14b) <- readProcessWithExitCode "./fpr" ["build", tmpDir </> "native_coeffects.fpr", "-o", tmpDir </> "native_coeffects"] ""
  expect ("native ./fpr build succeeds for coeffects: " ++ out14b ++ err14b) (ec14b == ExitSuccess)
  (ec14r, out14r, err14r) <- readProcessWithExitCode (tmpDir </> "native_coeffects") [] ""
  expect ("native coeffects binary runs: " ++ out14r ++ err14r) (ec14r == ExitSuccess)
  expect ("native coeffects output matches Sol (35105), got: " ++ show out14r) ("35105" `isInfixOf` out14r)

  -- 15. Milestone 2 `sol --requirements` inspection (valid and invalid)
  (ec15a, out15a, err15a) <- readProcessWithExitCode "./fpr" ["sol", "--requirements", tmpDir </> "sol_managed.sol"] ""
  expect ("sol --requirements exits 0 for valid script: " ++ out15a ++ err15a) (ec15a == ExitSuccess)
  expect
    ("sol --requirements lists coeffects and managed providers, got: " ++ show out15a)
    ("ResA : Int  [provided: managed]" `isInfixOf` out15a && "Static check: OK" `isInfixOf` out15a && not ("acq:A" `isInfixOf` out15a))

  writeSource
    (tmpDir </> "sol_req_fail.sol")
    ( unlines
        [ "SecretCfg = Coeffect String.",
          "needCfg : Unit -> String | coeffect SecretCfg.",
          "needCfg _ = get SecretCfg.",
          "> needCfg Unit."
        ]
    )
  (ec15b, out15b, err15b) <- readProcessWithExitCode "./fpr" ["sol", "--requirements", tmpDir </> "sol_req_fail.sol"] ""
  expect "sol --requirements exits non-zero for unsatisfied coeffect" (ec15b /= ExitSuccess)
  expect ("sol --requirements reports Static check: FAILED, got: " ++ show out15b) ("Static check: FAILED" `isInfixOf` out15b)

  -- 16. Milestone 3 static checking: perform, handle, forward, exit, partial handlers, | pure discharge
  t16 <-
    parseTops $
      unlines
        [ "Math = Effect { add : Int -> Int -> Int, neg : Int -> Int }.",
          "badPerform : Int -> Int | effect IO.",
          "badPerform x = perform Math.add x 1.",
          "badOp : Int -> Int | effect Math.",
          "badOp x = perform Math.mul x 2.",
          "badArity : Int -> Int | effect Math.",
          "badArity x = perform Math.add x.",
          "badPartial x = handle Math.add a b -> a + b in { perform Math.add x 1 }.",
          "badExit x = exit x.",
          "badForwardOutside x = forward Math.neg x.",
          "badForwardNoOuter : Int -> Int | effect IO.",
          "badForwardNoOuter x = handle Math.add a b -> a + b | Math.neg a -> forward Math.neg a in { perform Math.neg x }.",
          "goodPureHandled : Int -> Int | pure.",
          "goodPureHandled x = handle Math.add a b -> a + b | Math.neg a -> 0 - a in { perform Math.add (perform Math.neg x) 10 }."
        ]
  let d16 = effectDiagnostics (checkEffects impureViewPrimitives t16)
  expectMsgs
    "Milestone 3 static checking"
    d16
    [ "in badPerform: effect 'Math' is not in scope",
      "in badOp: The effect `Math` has no operation `mul`.",
      "in badArity: operation 'Math.add' expects 2 argument(s), got 1",
      "in badPartial: handler for effect 'Math' is missing operation(s): neg",
      "in badExit: 'exit' can only be used inside a 'handle' clause",
      "in badForwardOutside: 'forward' can only be used inside a 'handle' clause",
      "in badForwardNoOuter: cannot forward 'Math.neg'"
    ]
  expect "goodPureHandled locally discharges Math inside | pure" (not (any ("goodPureHandled" `isInfixOf`) (map diagnosticBody d16)))

  -- 17. Milestone 3 Sol runtime: perform, pattern-matching handle, single-shot resumption
  writeSource
    (tmpDir </> "sol_effects_basic.sol")
    ( unlines
        [ "Decision = Type (Use Int | Skip).",
          "Resolve = Effect { ask : Int -> Decision }.",
          "compute : Int -> Int | effect Resolve.",
          "compute x = case perform Resolve.ask x of Use n -> n * 2 | Skip -> 0.",
          "runBoth : Int -> Int | effect Resolve.",
          "runBoth x = compute x + compute (x + 1).",
          "> r = handle Resolve.ask 0 -> Skip | Resolve.ask n -> Use (n + 10) in { runBoth 0 }; print r."
        ]
    )
  (ec17, out17, err17) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_effects_basic.sol"] ""
  expect ("sol basic effects runtime passes: " ++ out17 ++ err17) (ec17 == ExitSuccess)
  expect ("sol basic effects output == 22, got: " ++ show out17) ("22" `isInfixOf` out17)

  -- 18. Milestone 3 Sol runtime: nested handlers + forward + masking
  writeSource
    (tmpDir </> "sol_effects_forward.sol")
    ( unlines
        [ "Ask = Effect { getVal : Int -> Int }.",
          "askTwice : Int -> Int | effect Ask.",
          "askTwice x = perform Ask.getVal x + perform Ask.getVal (x + 10).",
          "> r = handle Ask.getVal n -> n * 100 in { handle Ask.getVal n -> if n < 5 then n + 1 else forward Ask.getVal n in { askTwice 2 } }; print r."
        ]
    )
  (ec18, out18, err18) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_effects_forward.sol"] ""
  expect ("sol forward runtime passes: " ++ out18 ++ err18) (ec18 == ExitSuccess)
  expect ("sol forward output == 1203, got: " ++ show out18) ("1203" `isInfixOf` out18)

  -- 19. Milestone 3 Sol runtime: scoped exit, skipping continuation, managed cleanup on exit, nested exiting handlers
  writeSource
    (tmpDir </> "sol_effects_exit.sol")
    ( unlines
        [ "Res = Coeffect Int.",
          "Warn = Effect { report : Int -> Unit }.",
          "Abort = Effect { fail : String -> Unit }.",
          "Outcome = Type (Done Int | Stopped Int).",
          "mkProv label val =",
          "  { acquire = fn _ -> (print \"acq:{label}\"; Ok val),",
          "    release = fn v -> (print \"rel:{label}:{v}\"; Ok Unit) }.",
          "work : Int -> Int | coeffect Res | effect Warn, IO.",
          "work x = perform Warn.report x; print \"AFTER_WARN\"; x + get Res.",
          "> r1 = handle Warn.report n -> if n > 5 then exit (Ok (Stopped n)) else Unit in { with managed (mkProv \"R\" 100) as Res in { Done (work 9) } }; print r1.",
          "> r2 = handle Abort.fail msg -> exit msg in { handle Warn.report n -> if n == 1 then exit \"inner\" else (perform Abort.fail \"outer\"; Unit) in { perform Warn.report 2; \"never\" } }; print r2."
        ]
    )
  (ec19, out19, err19) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_effects_exit.sol"] ""
  expect ("sol exit runtime passes: " ++ out19 ++ err19) (ec19 == ExitSuccess)
  expect
    ("sol exit skips continuation, releases managed resource, and nests exiting handlers, got: " ++ show out19)
    ( "acq:R" `isInfixOf` out19
        && "rel:R:100" `isInfixOf` out19
        && "Stopped 9" `isInfixOf` out19
        && "outer" `isInfixOf` out19
        && not ("AFTER_WARN" `isInfixOf` out19)
    )

  -- 20. Milestone 3 native FP-RISC (`./fpr build` + run native binary): perform + handle + forward + exit
  writeSource
    (tmpDir </> "native_effects.fpr")
    ( unlines
        [ "Ask = Effect { getVal : Int -> Int }.",
          "Warn = Effect { report : Int -> Unit }.",
          "askTwice : Int -> Int | effect Ask.",
          "askTwice x = perform Ask.getVal x + perform Ask.getVal (x + 10).",
          "checkedWork : Int -> Int | effect Warn.",
          "checkedWork x = perform Warn.report x; x + 1.",
          "main = a = handle Ask.getVal n -> n * 100 in { handle Ask.getVal n -> if n < 5 then n + 1 else forward Ask.getVal n in { askTwice 2 } }; b = handle Warn.report n -> if n > 5 then exit (n * 10) else Unit in { checkedWork 7 }; print (str (a * 1000 + b))."
        ]
    )
  (ec20b, out20b, err20b) <- readProcessWithExitCode "./fpr" ["build", tmpDir </> "native_effects.fpr", "-o", tmpDir </> "native_effects"] ""
  expect ("native ./fpr build succeeds for effects: " ++ out20b ++ err20b) (ec20b == ExitSuccess)
  (ec20r, out20r, err20r) <- readProcessWithExitCode (tmpDir </> "native_effects") [] ""
  expect ("native effects binary runs: " ++ out20r ++ err20r) (ec20r == ExitSuccess)
  expect ("native effects output == 1203070, got: " ++ show out20r) ("1203070" `isInfixOf` out20r)

  -- 21. Milestone 4: sol/lib/ops.sol transactional file conflict recovery + commit stages + non-empty managed workspace cleanup
  writeSource
    (tmpDir </> "sol_ops_workflow.sol")
    ( unlines
        [ "Ops = use \"sol/lib/ops\".",
          "P = use \"sol/lib/proc\".",
          "> writePath \"" ++ tmpDir ++ "/existing.txt\" \"old-content\".",
          "> r = with managed (Ops.tempWorkspace \"ops-m4\") as Ops.Workspace in {",
          "    stage \"Generate RTL\" {",
          "      wsDir = get Ops.Workspace;",
          "      ws = Ops.workspacePath \"rtl.v\";",
          "      nestedDir = Ops.workspacePath \"sub\";",
          "      nestedFile = Ops.workspacePath \"sub/netlist.json\";",
          "      mkdirp nestedDir;",
          "      writePath ws \"module top; endmodule\";",
          "      writePath nestedFile \"netlist-body\";",
          "      handle",
          "          Ops.FileRead.readText p -> mapErr (fn e -> str e) (Try.readPath p)",
          "        | Ops.FileRead.exists p -> exists p",
          "        | Ops.FileWrite.writeText p s -> (writePath p s; Ok Unit)",
          "        | Ops.FileWrite.remove p -> (rm p; Ok Unit)",
          "        | Ops.FileConflict.resolve info -> if info.generated then Ops.Replace else Ops.Skip",
          "      in {",
          "        _ = Ops.writeChecked \"" ++ tmpDir ++ "/existing.txt\" \"new-content\" False;",
          "        _ = Ops.writeChecked \"" ++ tmpDir ++ "/generated.txt\" \"gen-v1\" True;",
          "        wsDir",
          "      }",
          "    }",
          "  };",
          "  cleaned = case r of Ok d -> not (exists d) | Err _ -> False;",
          "  c1 = readPath \"" ++ tmpDir ++ "/existing.txt\";",
          "  c2 = readPath \"" ++ tmpDir ++ "/generated.txt\";",
          "  print \"{c1}|{c2}|{cleaned}\"."
        ]
    )

  (ec21, out21, err21) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_ops_workflow.sol"] ""
  expect ("sol ops workflow passes: " ++ out21 ++ err21) (ec21 == ExitSuccess)
  expect ("sol ops conflict policy preserved existing, wrote generated, and cleaned non-empty workspace, got: " ++ show out21) ("old-content|gen-v1|True" `isInfixOf` out21)

  -- 22. Milestone 4: Ops.runWithRetry with ProcessFailure policy (mock Process handler)
  writeSource
    (tmpDir </> "sol_ops_retry.sol")
    ( unlines
        [ "Ops = use \"sol/lib/ops\".",
          "P = use \"sol/lib/proc\".",
          "> r = stage \"Synthesis\" {",
          "    handle",
          "        Ops.Process.run (ProcessSpec argv _ _ _ _) ->",
          "          (case argv of",
          "            \"fail-once\" :: _ -> Ok (ProcessResult 1 \"\" \"seed-clash\")",
          "          | \"ok-seed\" :: _ -> Ok (ProcessResult 0 \"routed-ok\" \"\")",
          "          | _ -> Err \"unexpected\")",
          "      | Ops.ProcessFailure.resolve info ->",
          "          if info.attempt < 3 then Ops.RetryWith (P.spec [\"ok-seed\"]) else Ops.Abandon",
          "    in {",
          "      Ops.runWithRetry 3 (P.spec [\"fail-once\"])",
          "    }",
          "  };",
          "  print r."
        ]
    )
  (ec22, out22, err22) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_ops_retry.sol"] ""
  expect ("sol ops retry passes: " ++ out22 ++ err22) (ec22 == ExitSuccess)
  expect ("sol ops retry recovered with RetryWith, got: " ++ show out22) ("routed-ok" `isInfixOf` out22)

  -- 23. Milestone 4: `sol --requirements` reports Stages + handled effects + managed coeffects
  (ec23, out23, err23) <- readProcessWithExitCode "./fpr" ["sol", "--requirements", tmpDir </> "sol_ops_workflow.sol"] ""
  expect ("sol --requirements exits 0 on ops workflow: " ++ out23 ++ err23) (ec23 == ExitSuccess)
  expect
    ("sol --requirements lists Stages and handled effects, got: " ++ show out23)
    ("Stages:" `isInfixOf` out23 && "Generate RTL" `isInfixOf` out23 && "[handled]" `isInfixOf` out23 && "[provided: managed]" `isInfixOf` out23)

  -- 24. Milestone 4: Ops.runWithRetry precondition rejects maxAttempts < 1
  writeSource
    (tmpDir </> "sol_ops_retry_bad.sol")
    ( unlines
        [ "Ops = use \"sol/lib/ops\".",
          "P = use \"sol/lib/proc\".",
          "> handle",
          "      Ops.Process.run _ -> Ok (ProcessResult 0 \"ok\" \"\")",
          "    | Ops.ProcessFailure.resolve _ -> Ops.Abandon",
          "  in {",
          "    Ops.runWithRetry 0 (P.spec [\"echo\"])",
          "  }."
        ]
    )
  (ec24, out24, err24) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_ops_retry_bad.sol"] ""
  expect ("sol rejects Ops.runWithRetry 0 via precondition: " ++ out24 ++ err24) (ec24 /= ExitSuccess)

  -- 25. Milestone 4: Lightweight multi-stage workflow (`>` per stage):
  --     stage 1 commits its artifact; stage 2 fails and rolls back its uncommitted write,
  --     preserving stage 1's committed artifact.
  writeSource
    (tmpDir </> "sol_ops_stages_fail.sol")
    ( unlines
        [ "Ops = use \"sol/lib/ops\".",
          "> stage \"Generate RTL\" {",
          "    writePath \"" ++ tmpDir ++ "/stage1.rtl\" \"committed-rtl\"",
          "  }.",
          "> stage \"Synthesis\" {",
          "    writePath \"" ++ tmpDir ++ "/stage2.netlist\" \"uncommitted-netlist\";",
          "    error \"synthesis failed\"",
          "  }."
        ]
    )
  (ec25, out25, err25) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_ops_stages_fail.sol"] ""
  expect ("sol multi-stage script exits non-zero when stage 2 fails: " ++ out25 ++ err25) (ec25 /= ExitSuccess)
  writeSource
    (tmpDir </> "sol_ops_stages_verify.sol")
    ( unlines
        [ "> s1 = readPath \"" ++ tmpDir ++ "/stage1.rtl\";",
          "  s2 = exists \"" ++ tmpDir ++ "/stage2.netlist\";",
          "  print \"{s1}|{s2}\"."
        ]
    )
  (ec25v, out25v, err25v) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_ops_stages_verify.sol"] ""
  expect ("stage verification script passes: " ++ out25v ++ err25v) (ec25v == ExitSuccess)
  expect ("stage 1 artifact preserved and stage 2 uncommitted write rolled back, got: " ++ show out25v) ("committed-rtl|False" `isInfixOf` out25v)

  -- 26. Milestone 5 Slice 1: callback effect/coeffect syntax, unbound vars, pure HOF rejection, and polymorphic propagation
  t26 <-
    parseTops $
      unlines
        [ "Cfg = Coeffect Int.",
          "Ask = Effect { bump : Int -> Int }.",
          "useAsk : Int -> Int | effect Ask.",
          "useAsk x = perform Ask.bump x.",
          "useCfg : Int -> Int | coeffect Cfg.",
          "useCfg x = x + get Cfg.",
          "pureHof : (Int -> Int) -> Int -> Int.",
          "pureHof f x = f x.",
          "polyTrav : (a -> b | coeffect c | effect e) -> List a -> List b | coeffect c | effect e.",
          "polyTrav f xs = case xs of Nil -> Nil | x :: r -> f x :: polyTrav f r.",
          "badUnboundEff : (Int -> Int) -> Int | effect e.",
          "badUnboundEff f = f 1.",
          "badUnboundCoeff : (Int -> Int) -> Int | coeffect c.",
          "badUnboundCoeff f = f 1.",
          "badPureVar : (Int -> Int | effect e) -> Int | pure | effect e.",
          "badPureVar f = f 1.",
          "pureCb : (Int -> Int | pure) -> Int -> Int .",
          "pureCb f x = f x.",
          "goodListMapNamed xs = handle Ask.bump n -> n + 1 in { List.map useAsk xs }.",
          "goodListMapLam xs = handle Ask.bump n -> n + 1 in { List.map (fn x -> perform Ask.bump x) xs }.",
          "goodUserHof x = with 5 as Cfg in { pureHof useCfg x }.",
          "badPureCb x = with 5 as Cfg in { pureCb useCfg x }.",
          "goodDischargedLam xs = List.map (fn x -> handle Ask.bump n -> n + 1 in { perform Ask.bump x }) xs.",
          "goodPolyHandled xs = with 5 as Cfg in { handle Ask.bump n -> n + 1 in { polyTrav (fn x -> perform Ask.bump (x + get Cfg)) xs } }.",
          "badPolyUnhandled : List Int -> List Int | effect IO.",
          "badPolyUnhandled xs = polyTrav useAsk xs.",
          "badPolyInPure : List Int -> List Int | pure.",
          "badPolyInPure xs = polyTrav useCfg xs."
        ]
  let d26 = effectDiagnostics (checkEffects impureViewPrimitives t26)
  expectMsgs
    "Milestone 5 Slice 1 static checking"
    d26
    [ "in badUnboundEff: unbound effect variable 'e' in signature",
      "in badUnboundCoeff: unbound coeffect variable 'c' in signature",
      "in badPureVar: signature cannot declare both '| pure' and coeffect/effect clauses",
      "in badPureCb: cannot pass effectful/coeffectful callback to pure higher-order function 'pureCb'",
      "in badPolyUnhandled: missing effect 'Ask'",
      "in badPolyInPure: function declared '| pure' cannot require coeffect 'Cfg'"
    ]
  expect "List.map is transparent to a handled callback (named)" (not (any ("goodListMapNamed" `isInfixOf`) (map diagnosticBody d26)))
  expect "List.map is transparent to a handled callback (lambda)" (not (any ("goodListMapLam" `isInfixOf`) (map diagnosticBody d26)))
  expect "a user higher-order function without | pure is transparent" (not (any ("goodUserHof" `isInfixOf`) (map diagnosticBody d26)))
  expect "locally discharged lambda is accepted by pure List.map" (not (any ("goodDischargedLam" `isInfixOf`) (map diagnosticBody d26)))
  expect "polyTrav with handled effect and provided coeffect passes" (not (any ("goodPolyHandled" `isInfixOf`) (map diagnosticBody d26)))

  -- 27. Milestone 5 Slice 1 Sol runtime + --requirements for polymorphic traversal
  writeSource
    (tmpDir </> "sol_hof_poly.sol")
    ( unlines
        [ "Scale = Coeffect Int.",
          "Ask = Effect { bump : Int -> Int }.",
          "traverse : (a -> b | coeffect c | effect e) -> (xs : List a | measure xs) -> List b | coeffect c | effect e.",
          "traverse f xs = case xs of Nil -> Nil | x :: r -> f x :: traverse f r.",
          "step : Int -> Int | coeffect Scale | effect Ask.",
          "step x = perform Ask.bump (x * get Scale).",
          "> r = with 10 as Scale in { handle Ask.bump n -> n + 2 in { traverse step [1, 2, 3] } }; print r."
        ]
    )
  (ec27, out27, err27) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_hof_poly.sol"] ""
  expect ("sol polymorphic traverse passes: " ++ out27 ++ err27) (ec27 == ExitSuccess)
  expect ("sol polymorphic traverse output == [12, 22, 32], got: " ++ show out27) ("12" `isInfixOf` out27 && "22" `isInfixOf` out27 && "32" `isInfixOf` out27)
  (ec27r, out27r, err27r) <- readProcessWithExitCode "./fpr" ["sol", "--requirements", tmpDir </> "sol_hof_poly.sol"] ""
  expect ("sol --requirements exits 0 on polymorphic traverse: " ++ out27r ++ err27r) (ec27r == ExitSuccess)
  expect ("sol --requirements prints polymorphic traverse contract, got: " ++ show out27r) ("traverse | coeffect c | effect e" `isInfixOf` out27r)

  -- 28. Milestone 5 Slice 1 native FP-RISC (`./fpr build` + run) for polymorphic traversal
  writeSource
    (tmpDir </> "native_hof_poly.fpr")
    ( unlines
        [ "Scale = Coeffect Int.",
          "Ask = Effect { bump : Int -> Int }.",
          "traverse : (a -> b | coeffect c | effect e) -> (xs : List a | measure xs) -> List b | coeffect c | effect e.",
          "traverse f xs = case xs of Nil -> Nil | x :: r -> f x :: traverse f r.",
          "step : Int -> Int | coeffect Scale | effect Ask.",
          "step x = perform Ask.bump (x * get Scale).",
          "sumList : (xs : List Int | measure xs) -> Int.",
          "sumList xs = case xs of Nil -> 0 | x :: r -> x + sumList r.",
          "main = ys = with 10 as Scale in { handle Ask.bump n -> n + 2 in { traverse step [1, 2, 3] } }; print (str (sumList ys))."
        ]
    )
  (ec28b, out28b, err28b) <- readProcessWithExitCode "./fpr" ["build", tmpDir </> "native_hof_poly.fpr", "-o", tmpDir </> "native_hof_poly"] ""
  expect ("native ./fpr build succeeds for polymorphic traverse: " ++ out28b ++ err28b) (ec28b == ExitSuccess)
  (ec28r, out28r, err28r) <- readProcessWithExitCode (tmpDir </> "native_hof_poly") [] ""
  expect ("native polymorphic traverse runs: " ++ out28r ++ err28r) (ec28r == ExitSuccess)
  expect ("native polymorphic traverse sum == 66, got: " ++ show out28r) ("66" `isInfixOf` out28r)

  -- 29. Milestone 5 Slice 2 Sol runtime: $exit twin lowering for polymorphic traverse & fold
  --     with mid-list exit (named callback + inline lambda), managed cleanup, and zero-overhead pure call
  writeSource
    (tmpDir </> "sol_hof_exit.sol")
    ( unlines
        [ "Res = Coeffect Int.",
          "Check = Effect { inspect : Int -> Int }.",
          "Outcome = Type (Done (List Int) | Aborted Int).",
          "mkProv label val =",
          "  { acquire = fn _ -> (print \"acq:{label}\"; Ok val),",
          "    release = fn v -> (print \"rel:{label}:{v}\"; Ok Unit) }.",
          "traverse : (a -> b | coeffect c | effect e) -> (xs : List a | measure xs) -> List b | coeffect c | effect e.",
          "traverse f xs = case xs of Nil -> Nil | x :: r -> f x :: traverse f r.",
          "foldE : (b -> a -> b | coeffect c | effect e) -> b -> (xs : List a | measure xs) -> b | coeffect c | effect e.",
          "foldE f acc xs = case xs of Nil -> acc | x :: r -> foldE f (f acc x) r.",
          "checkItem : Int -> Int | coeffect Res | effect Check, IO.",
          "checkItem x = print \"visit:{x}\"; perform Check.inspect x + get Res.",
          "pureDouble : Int -> Int | pure.",
          "pureDouble x = x * 2.",
          "> pureRes = traverse pureDouble [1, 2, 3];",
          "  r1 = handle Check.inspect n -> if n > 5 then exit (Ok (Aborted n)) else n * 10 in {",
          "    with managed (mkProv \"W\" 1) as Res in {",
          "      Done (traverse checkItem [2, 9, 4])",
          "    }",
          "  };",
          "  r2 = handle Check.inspect n -> if n == 7 then exit (0 - 7) else n in {",
          "    foldE (fn acc x -> (print \"fold:{x}\"; acc + perform Check.inspect x)) 0 [1, 2, 7, 99]",
          "  };",
          "  print \"{pureRes}|{r1}|{r2}\"."
        ]
    )
  (ec29, out29, err29) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_hof_exit.sol"] ""
  expect ("sol polymorphic HOF mid-list exit passes: " ++ out29 ++ err29) (ec29 == ExitSuccess)
  expect
    ("sol HOF mid-list exit short-circuits, releases managed resource, and keeps pure call unboxed, got: " ++ show out29)
    ( "acq:W" `isInfixOf` out29
        && "visit:2" `isInfixOf` out29
        && "visit:9" `isInfixOf` out29
        && not ("visit:4" `isInfixOf` out29)
        && "rel:W:1" `isInfixOf` out29
        && "Aborted 9" `isInfixOf` out29
        && "fold:1" `isInfixOf` out29
        && "fold:2" `isInfixOf` out29
        && "fold:7" `isInfixOf` out29
        && not ("fold:99" `isInfixOf` out29)
        && "|-7" `isInfixOf` out29
        && "[2, 4, 6]" `isInfixOf` out29
    )

  -- 30. Milestone 5 Slice 2 native FP-RISC (`./fpr build` + run): polymorphic traverse & fold mid-list exit
  writeSource
    (tmpDir </> "native_hof_exit.fpr")
    ( unlines
        [ "Res = Coeffect Int.",
          "Check = Effect { inspect : Int -> Int }.",
          "mkProv val =",
          "  { acquire = fn _ -> (print \"acq\"; Ok val),",
          "    release = fn v -> (print \"rel:{v}\"; Ok Unit) }.",
          "traverse : (a -> b | coeffect c | effect e) -> (xs : List a | measure xs) -> List b | coeffect c | effect e.",
          "traverse f xs = case xs of Nil -> Nil | x :: r -> f x :: traverse f r.",
          "foldE : (b -> a -> b | coeffect c | effect e) -> b -> (xs : List a | measure xs) -> b | coeffect c | effect e.",
          "foldE f acc xs = case xs of Nil -> acc | x :: r -> foldE f (f acc x) r.",
          "sumList : (xs : List Int | measure xs) -> Int.",
          "sumList xs = case xs of Nil -> 0 | x :: r -> x + sumList r.",
          "checkItem : Int -> Int | coeffect Res | effect Check, IO.",
          "checkItem x = print \"v:{x}\"; perform Check.inspect x + get Res.",
          "pureDouble : Int -> Int | pure.",
          "pureDouble x = x * 2.",
          "main =",
          "  p = sumList (traverse pureDouble [1, 2, 3]);",
          "  r1 = handle Check.inspect n -> if n > 5 then exit (Ok (0 - n)) else n * 10 in {",
          "    with managed (mkProv 1) as Res in {",
          "      sumList (traverse checkItem [2, 9, 4])",
          "    }",
          "  };",
          "  n1 = case r1 of Ok v -> v | Err _ -> 999;",
          "  r2 = handle Check.inspect n -> if n == 7 then exit (0 - 7) else n in {",
          "    foldE (fn acc x -> (print \"f:{x}\"; acc + perform Check.inspect x)) 0 [1, 2, 7, 99]",
          "  };",
          "  print \"{p}|{n1}|{r2}\"."
        ]
    )
  (ec30b, out30b, err30b) <- readProcessWithExitCode "./fpr" ["build", tmpDir </> "native_hof_exit.fpr", "-o", tmpDir </> "native_hof_exit"] ""
  expect ("native ./fpr build succeeds for polymorphic HOF mid-list exit: " ++ out30b ++ err30b) (ec30b == ExitSuccess)
  (ec30r, out30r, err30r) <- readProcessWithExitCode (tmpDir </> "native_hof_exit") [] ""
  expect ("native polymorphic HOF mid-list exit runs: " ++ out30r ++ err30r) (ec30r == ExitSuccess)
  expect
    ("native HOF mid-list exit matches Sol behavior, got: " ++ show out30r)
    ( "acq" `isInfixOf` out30r
        && "v:2" `isInfixOf` out30r
        && "v:9" `isInfixOf` out30r
        && not ("v:4" `isInfixOf` out30r)
        && "rel:1" `isInfixOf` out30r
        && "f:1" `isInfixOf` out30r
        && "f:2" `isInfixOf` out30r
        && "f:7" `isInfixOf` out30r
        && not ("f:99" `isInfixOf` out30r)
        && "12|-9|-7" `isInfixOf` out30r
    )

  -- 31. Milestone 5 Slice 3 Sol runtime: std/effect module (traverse, fold, each, filter, filterMap, any, all, foldRange, times + mid-list exit)
  writeSource
    (tmpDir </> "sol_std_effect.sol")
    ( unlines
        [ "E = use \"std/effect\".",
          "Mul = Coeffect Int.",
          "Step = Effect { on : Int -> Int }.",
          "scaled : Int -> Int | coeffect Mul | effect Step.",
          "scaled x = perform Step.on (x * get Mul).",
          "> r =",
          "    with 2 as Mul in {",
          "      handle Step.on n -> n + 1 in {",
          "        t = E.traverse scaled [1, 2, 3];",
          "        f = E.fold (fn acc x -> acc + scaled x) 0 [1, 2, 3];",
          "        flt = E.filter (fn x -> scaled x > 4) [1, 2, 3];",
          "        fm = E.filterMap (fn x -> if x == 2 then None else Some (scaled x)) [1, 2, 3];",
          "        a1 = E.any (fn x -> scaled x == 5) [1, 2, 3];",
          "        a2 = E.all (fn x -> scaled x > 0) [1, 2, 3];",
          "        fr = E.foldRange (fn acc i -> acc + scaled i) 0 1 3;",
          "        _ = E.each (fn x -> ( _ = scaled x; Unit )) [1, 2];",
          "        _ = E.times 2 (fn i -> ( _ = scaled i; Unit ));",
          "        (t, f, flt, fm, a1, a2, fr)",
          "      }",
          "    };",
          "  ex = handle Step.on n -> if n > 4 then exit (0 - n) else n in {",
          "    E.fold (fn acc x -> acc + perform Step.on x) 0 [1, 2, 6, 9]",
          "  };",
          "  print \"{r}|{ex}\"."
        ]
    )
  (ec31, out31, err31) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_std_effect.sol"] ""
  expect ("sol std/effect passes: " ++ out31 ++ err31) (ec31 == ExitSuccess)
  expect
    ("sol std/effect results verified, got: " ++ show out31)
    ( "[3, 5, 7]" `isInfixOf` out31
        && "15" `isInfixOf` out31
        && "[2, 3]" `isInfixOf` out31
        && "[3, 7]" `isInfixOf` out31
        && "True" `isInfixOf` out31
        && "|-6" `isInfixOf` out31
    )

  -- 32. Milestone 5 Slice 3 native FP-RISC (`./fpr build` + run): std/effect with handler + exit
  writeSource
    (tmpDir </> "native_std_effect.fpr")
    ( unlines
        [ "E = use \"std/effect\".",
          "Mul = Coeffect Int.",
          "Step = Effect { on : Int -> Int }.",
          "scaled : Int -> Int | coeffect Mul | effect Step.",
          "scaled x = perform Step.on (x * get Mul).",
          "sumList : (xs : List Int | measure xs) -> Int.",
          "sumList xs = case xs of Nil -> 0 | x :: r -> x + sumList r.",
          "main =",
          "  res = with 2 as Mul in {",
          "    handle Step.on n -> n + 1 in {",
          "      t = sumList (E.traverse scaled [1, 2, 3]);",
          "      f = E.fold (fn acc x -> acc + scaled x) 0 [1, 2, 3];",
          "      fr = E.foldRange (fn acc i -> acc + scaled i) 0 1 3;",
          "      t + f + fr",
          "    }",
          "  };",
          "  ex = handle Step.on n -> if n > 4 then exit (0 - n) else n in {",
          "    E.fold (fn acc x -> acc + perform Step.on x) 0 [1, 2, 6, 9]",
          "  };",
          "  print \"{res}|{ex}\"."
        ]
    )
  (ec32b, out32b, err32b) <- readProcessWithExitCode "./fpr" ["build", tmpDir </> "native_std_effect.fpr", "-o", tmpDir </> "native_std_effect"] ""
  expect ("native ./fpr build succeeds for std/effect: " ++ out32b ++ err32b) (ec32b == ExitSuccess)
  (ec32r, out32r, err32r) <- readProcessWithExitCode (tmpDir </> "native_std_effect") [] ""
  expect ("native std/effect binary runs: " ++ out32r ++ err32r) (ec32r == ExitSuccess)
  expect ("native std/effect output == 45|-6, got: " ++ show out32r) ("45|-6" `isInfixOf` out32r)

  -- 33. Milestone 5 Slice 4: 3-way conformance across Native AOT, Sol VM (SOL_JIT=0), and Sol JIT (SOL_JIT=1)
  let sharedDefs =
        [ "E = use \"std/effect\".",
          "Bias = Coeffect Int.",
          "Res = Coeffect Int.",
          "Acc = Effect { step : Int -> Int }.",
          "Gate = Effect { check : Int -> Int }.",
          "mkProv val =",
          "  { acquire = fn _ -> (print \"acq:{val}\"; Ok val),",
          "    release = fn v -> (print \"rel:{v}\"; Ok Unit) }.",
          "sumList : (xs : List Int | measure xs) -> Int.",
          "sumList xs = case xs of Nil -> 0 | x :: r -> x + sumList r.",
          "work : Int -> Int | coeffect Bias | effect Acc.",
          "work x = perform Acc.step (x + get Bias).",
          "checkItem : Int -> Int | coeffect Res | effect Gate, IO.",
          "checkItem x = print \"it:{x}\"; perform Gate.check x + get Res.",
          "pureInc : Int -> Int | pure.",
          "pureInc x = x + 1.",
          "runAll : Unit -> Unit.",
          "runAll _ =",
          "  p = sumList (E.traverse pureInc [10, 20, 30]);",
          "  hot = with 3 as Bias in {",
          "    handle Acc.step n -> n * 10 in {",
          "      handle Acc.step n -> if n < 50 then n + 1 else forward Acc.step n in {",
          "        a = E.foldRange (fn acc i -> acc + work i) 0 1 200;",
          "        b = with 10 as Bias in { work 5 };",
          "        a + b",
          "      }",
          "    }",
          "  };",
          "  ex1 = handle Gate.check n -> if n > 5 then exit (Ok (0 - n)) else n * 2 in {",
          "    with managed (mkProv 7) as Res in {",
          "      sumList (E.traverse checkItem [2, 8, 4])",
          "    }",
          "  };",
          "  v1 = case ex1 of Ok v -> v | Err _ -> 999;",
          "  ex2 = handle Gate.check n -> if n == 6 then exit (0 - 6) else n in {",
          "    E.fold (fn acc x -> (print \"f:{x}\"; acc + perform Gate.check x)) 0 [1, 2, 6, 99]",
          "  };",
          "  print \"{p}|{hot}|{v1}|{ex2}\"."
        ]
  writeSource (tmpDir </> "conform.fpr") (unlines (sharedDefs ++ ["main = runAll Unit."]))
  writeSource (tmpDir </> "conform.sol") (unlines (sharedDefs ++ ["> runAll Unit."]))
  (ec33b, out33b, err33b) <- readProcessWithExitCode "./fpr" ["build", tmpDir </> "conform.fpr", "-o", tmpDir </> "conform"] ""
  expect ("native conformance build succeeds: " ++ out33b ++ err33b) (ec33b == ExitSuccess)
  (ec33n, out33n, err33n) <- readProcessWithExitCode (tmpDir </> "conform") [] ""
  expect ("native conformance binary runs: " ++ out33n ++ err33n) (ec33n == ExitSuccess)
  baseEnv <- getEnvironment
  let runSolJit val =
        let env' = ("SOL_JIT", val) : filter ((/= "SOL_JIT") . fst) baseEnv
         in readCreateProcessWithExitCode ((proc "./fpr" ["sol", tmpDir </> "conform.sol"]) {env = Just env'}) ""
  (ec33v, out33v, err33v) <- runSolJit "0"
  expect ("sol VM (SOL_JIT=0) conformance runs: " ++ out33v ++ err33v) (ec33v == ExitSuccess)
  (ec33j, out33j, err33j) <- runSolJit "1"
  expect ("sol JIT (SOL_JIT=1) conformance runs: " ++ out33j ++ err33j) (ec33j == ExitSuccess)
  expect ("native == Sol VM stdout: native=" ++ show out33n ++ " vm=" ++ show out33v) (out33n == out33v)
  expect ("native == Sol JIT stdout: native=" ++ show out33n ++ " jit=" ++ show out33j) (out33n == out33j)
  expect ("conformance short-circuited and released managed resource: " ++ show out33n)
    ("acq:7" `isInfixOf` out33n && "rel:7" `isInfixOf` out33n && not ("it:4" `isInfixOf` out33n) && not ("f:99" `isInfixOf` out33n))

  -- 34. Milestone 5 Slice 4: Native handler + effectful HOF specialization remarks verification
  writeSource
    (tmpDir </> "spec_eff.fpr")
    ( unlines
        [ "E = use \"std/effect\".",
          "Bias = Coeffect Int.",
          "Acc = Effect { step : Int -> Int }.",
          "work : Int -> Int | coeffect Bias | effect Acc.",
          "work x = perform Acc.step (x + get Bias).",
          "main =",
          "  r = with 3 as Bias in {",
          "    handle Acc.step n -> n * 2 in {",
          "      E.foldRange (fn acc i -> acc + work i) 0 1 200",
          "    }",
          "  };",
          "  print \"{r}\"."
        ]
    )
  (ec34b, out34b, err34b) <- readProcessWithExitCode "./fpr" ["build", "--remarks=all", tmpDir </> "spec_eff.fpr", "-o", tmpDir </> "spec_eff"] ""
  expect ("native specialization build succeeds: " ++ out34b ++ err34b) (ec34b == ExitSuccess)
  let remarks34 = out34b ++ err34b
  expect ("foldRange specialized in native build: " ++ remarks34) ("callback specialization attempt for `foldRange" `isInfixOf` remarks34 && ": applied" `isInfixOf` remarks34)
  expect ("_foldRangeGo specialized in native build: " ++ remarks34) ("callback specialization attempt for `_foldRangeGo" `isInfixOf` remarks34)
  expect ("effectful helper work inlined into main: " ++ remarks34) ("inline attempt for `work`: applied" `isInfixOf` remarks34)
  (ec34r, out34r, err34r) <- readProcessWithExitCode (tmpDir </> "spec_eff") [] ""
  expect ("native specialized binary runs: " ++ out34r ++ err34r) (ec34r == ExitSuccess)
  expect ("native specialized output == 41400, got: " ++ show out34r) ("41400" `isInfixOf` out34r)

  -- 35. Milestone 6 Slice 1: `sol --effects`, `sol --plan`, and `sol --check` without executing side effects
  writeSource
    (tmpDir </> "sol_m6_inspect.sol")
    ( unlines
        [ "Ws = Coeffect String.",
          "Build = Effect { run : Int -> Int }.",
          "Warn = Effect { emit : String -> Unit }.",
          "mkWs _ = { acquire = fn _ -> Ok \"/tmp/ws\", release = fn _ -> Ok Unit }.",
          "step : Int -> Int | coeffect Ws | effect Build, Warn.",
          "step x =",
          "  _ = get Ws;",
          "  if x > 0 then (perform Warn.emit \"pos\"; perform Build.run x) else 0.",
          ">! stage \"Preflight\" {",
          "    print \"SHOULD_NOT_EXECUTE\";",
          "    0",
          "  }.",
          "> stage \"Build\" {",
          "    with managed (mkWs Unit) as Ws in {",
          "      handle",
          "          Build.run n -> n + 1",
          "        | Warn.emit _ -> exit (0 - 1)",
          "      in {",
          "        step 5",
          "      }",
          "    }",
          "  }."
        ]
    )
  (ec35e, out35e, err35e) <- readProcessWithExitCode "./fpr" ["sol", "--effects", tmpDir </> "sol_m6_inspect.sol"] ""
  expect ("sol --effects exits 0: " ++ out35e ++ err35e) (ec35e == ExitSuccess)
  expect
    ("sol --effects reports handled/exiting effects and contracts without running, got: " ++ show out35e)
    ( "Effects for" `isInfixOf` out35e
        && "Build { run : Int -> Int }  [handled]" `isInfixOf` out35e
        && "Warn { emit : String -> Unit }  [handled]  [exiting]" `isInfixOf` out35e
        && "step | effect Build, Warn" `isInfixOf` out35e
        && "Static check: OK" `isInfixOf` out35e
        && not ("SHOULD_NOT_EXECUTE" `isInfixOf` out35e)
    )
  (ec35p, out35p, err35p) <- readProcessWithExitCode "./fpr" ["sol", "--plan", tmpDir </> "sol_m6_inspect.sol"] ""
  expect ("sol --plan exits 0: " ++ out35p ++ err35p) (ec35p == ExitSuccess)
  expect
    ("sol --plan reports immediate/transactional statements, stages, providers, handlers, and branches, got: " ++ show out35p)
    ( "Statement 1 [immediate >!]" `isInfixOf` out35p
        && "Stage: Preflight" `isInfixOf` out35p
        && "Statement 2 [transactional >]" `isInfixOf` out35p
        && "Stage: Build" `isInfixOf` out35p
        && "Provide [managed]: Ws" `isInfixOf` out35p
        && "Handle: Build, Warn" `isInfixOf` out35p
        && "Conditional (2 branches)" `isInfixOf` out35p
        && "Perform: Warn.emit" `isInfixOf` out35p
        && "Perform: Build.run" `isInfixOf` out35p
        && not ("SHOULD_NOT_EXECUTE" `isInfixOf` out35p)
    )
  (ec35c, out35c, err35c) <- readProcessWithExitCode "./fpr" ["sol", "--check", tmpDir </> "sol_m6_inspect.sol"] ""
  expect ("sol --check exits 0 without running: " ++ out35c ++ err35c) (ec35c == ExitSuccess)
  expect ("sol --check prints OK and skips execution, got: " ++ show out35c) ("OK" `isInfixOf` out35c && not ("SHOULD_NOT_EXECUTE" `isInfixOf` out35c))

  writeSource
    (tmpDir </> "sol_m6_check_bad.sol")
    ( unlines
        [ "addOne : Int -> Int.",
          "addOne x = x + \"bad\".",
          "> addOne 1."
        ]
    )
  (ec35cb, out35cb, err35cb) <- readProcessWithExitCode "./fpr" ["sol", "--check", tmpDir </> "sol_m6_check_bad.sol"] ""
  expect ("sol --check rejects type error: " ++ out35cb ++ err35cb) (ec35cb /= ExitSuccess)

  -- 36. Milestone 6 Slice 2: `sol --trace` (stderr) and `sol --trace=FILE` with secret redaction & zero-overhead default
  writeSource
    (tmpDir </> "sol_m6_trace.sol")
    ( unlines
        [ "ApiToken = Coeffect String.",
          "Ws = Coeffect String.",
          "Work = Effect { run : Int -> Int }.",
          "Abort = Effect { stop : Int -> Unit }.",
          "mkWs _ = { acquire = fn _ -> Ok \"/tmp/ws\", release = fn _ -> Ok Unit }.",
          "doWork : Int -> Int | coeffect ApiToken, Ws | effect Work.",
          "doWork x = _ = get ApiToken; _ = get Ws; perform Work.run x.",
          "> stage \"Build\" {",
          "    r1 = with \"super-secret-xyz\" as ApiToken in {",
          "      with managed (mkWs Unit) as Ws in {",
          "        handle Work.run n -> n * 10 in {",
          "          handle Work.run n -> if n < 5 then n + 1 else forward Work.run n in {",
          "            doWork 2 + doWork 6",
          "          }",
          "        }",
          "      }",
          "    };",
          "    r2 = handle Abort.stop code -> exit code in {",
          "      perform Abort.stop 42;",
          "      0",
          "    };",
          "    print \"{r1}|{r2}\"",
          "  }."
        ]
    )
  -- Default run without --trace emits zero [trace] lines
  (ec36off, out36off, err36off) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_m6_trace.sol"] ""
  expect ("sol default run without --trace passes: " ++ out36off ++ err36off) (ec36off == ExitSuccess)
  expect ("sol default run output == Ok 63|42 and no trace lines, got out=" ++ show out36off ++ " err=" ++ show err36off) ("Ok 63|42" `isInfixOf` out36off && not ("[trace]" `isInfixOf` (out36off ++ err36off)))
  -- --trace writes structured events to stderr with secret redaction
  (ec36err, out36err, err36err) <- readProcessWithExitCode "./fpr" ["sol", "--trace", tmpDir </> "sol_m6_trace.sol"] ""
  expect ("sol --trace passes: " ++ out36err ++ err36err) (ec36err == ExitSuccess)
  expect
    ("sol --trace records stage, redacted secret coeffect, managed lifecycle, perform/forward, and handler exit, got: " ++ show err36err)
    ( "Ok 63|42" `isInfixOf` out36err
        && "[trace] stage.enter Build" `isInfixOf` err36err
        && "[trace] stage.exit Build" `isInfixOf` err36err
        && "[trace] provide.enter ApiToken <redacted>" `isInfixOf` err36err
        && "[trace] provide.exit ApiToken" `isInfixOf` err36err
        && "[trace] managed.acquire Ws" `isInfixOf` err36err
        && "[trace] managed.release Ws" `isInfixOf` err36err
        && "[trace] perform Work.run" `isInfixOf` err36err
        && "[trace] forward Work.run" `isInfixOf` err36err
        && "[trace] perform Abort.stop" `isInfixOf` err36err
        && "[trace] handler.exit" `isInfixOf` err36err
        && not ("super-secret-xyz" `isInfixOf` err36err)
    )
  -- --trace=FILE writes trace to file instead of stderr
  let traceFile = tmpDir </> "run.trace"
  (ec36f, out36f, err36f) <- readProcessWithExitCode "./fpr" ["sol", "--trace=" ++ traceFile, tmpDir </> "sol_m6_trace.sol"] ""
  expect ("sol --trace=FILE passes: " ++ out36f ++ err36f) (ec36f == ExitSuccess)
  traceBody <- readFile traceFile
  expect
    ("sol --trace=FILE writes events to file and keeps stderr clean, got file=" ++ show traceBody ++ " err=" ++ show err36f)
    ( not ("[trace]" `isInfixOf` err36f)
        && "[trace] stage.enter Build" `isInfixOf` traceBody
        && "[trace] provide.enter ApiToken <redacted>" `isInfixOf` traceBody
        && "[trace] handler.exit" `isInfixOf` traceBody
        && not ("super-secret-xyz" `isInfixOf` traceBody)
    )

  -- 37. Milestone 6 Slice 3: `sol/lib/ops.sol` dry-run & test fixture handlers (zero host disk mutation / zero subprocesses)
  writeSource
    (tmpDir </> "sol_m6_dryrun.sol")
    ( unlines
        [ "Ops = use \"sol/lib/ops\".",
          "P = use \"sol/lib/proc\".",
          "dryWorkflow : Unit -> Result String String | coeffect Ops.Workspace | effect Ops.FileRead, Ops.FileWrite, Ops.FileConflict, Ops.Process, Ops.ProcessFailure, Ops.Warning.",
          "dryWorkflow _ =",
          "  outPath = Ops.workspacePath \"out.v\";",
          "  perform Ops.Warning.report \"dry-run notice\";",
          "  _ = Ops.writeChecked \"" ++ tmpDir ++ "/never_written.txt\" \"hello\" True;",
          "  _ = Ops.writeChecked \"/virtual/existing.txt\" \"updated\" False;",
          "  res = Ops.runWithRetry 2 (P.spec [\"yosys\", \"-V\"]);",
          "  case res of",
          "    Ok (ProcessResult 0 out _) -> Ok \"{outPath}:{out}\"",
          "  | Ok (ProcessResult code _ _) -> Err \"code:{code}\"",
          "  | Err e -> Err e.",
          "> fixtures = [(\"/virtual/existing.txt\", \"original\")];",
          "  procs = [(\"yosys\", ProcessResult 0 \"yosys-mock-ok\" \"\")];",
          "  r = with managed (Ops.dryRunWorkspace \"/virtual/ws\") as Ops.Workspace in {",
          "    handle",
          "        Ops.FileRead.readText p -> Ops.fixtureRead fixtures p",
          "      | Ops.FileRead.exists p -> Ops.fixtureExists fixtures p",
          "      | Ops.FileWrite.writeText p s -> Ops.dryRunWrite p s",
          "      | Ops.FileWrite.remove p -> Ops.dryRunRemove p",
          "      | Ops.FileConflict.resolve info -> Ops.defaultConflictPolicy info",
          "      | Ops.Process.run spec -> Ops.mockProcessFrom procs spec",
          "      | Ops.ProcessFailure.resolve info -> Ops.retryUpTo 2 info",
          "      | Ops.Warning.report msg -> Ops.ignoreWarning msg",
          "    in {",
          "      dryWorkflow Unit",
          "    }",
          "  };",
          "  diskTouched = exists \"" ++ tmpDir ++ "/never_written.txt\";",
          "  print \"{r}|{diskTouched}\"."
        ]
    )
  (ec37, out37, err37) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_m6_dryrun.sol"] ""
  expect ("sol ops dry-run workflow passes: " ++ out37 ++ err37) (ec37 == ExitSuccess)
  expect
    ("sol ops dry-run returned mocked output without touching host disk, got: " ++ show out37)
    ("/virtual/ws/out.v:yosys-mock-ok" `isInfixOf` out37 && "|False" `isInfixOf` out37)

  -- 38. Milestone 6 Slice 4: stage journals & `sol --resume` (skip completed stage, refuse on modified script)
  let resumeStateDir = tmpDir </> "sol-state-resume"
      resumeScript = tmpDir </> "sol_m6_resume.sol"
      failFlag = tmpDir </> "fail_stage2.flag"
      s1Count = tmpDir </> "resume_stage1.runs"
      s1Out = tmpDir </> "resume_stage1.rtl"
      s2Out = tmpDir </> "resume_stage2.netlist"
      s3Out = tmpDir </> "resume_stage3.bit"
      resumeEnv = ("SOL_STATE_DIR", resumeStateDir) : filter ((/= "SOL_STATE_DIR") . fst) baseEnv
      runResume args' = readCreateProcessWithExitCode ((proc "./fpr" ("sol" : args')) {env = Just resumeEnv}) ""
      resumeSrc =
        unlines
          [ "> stage \"Generate RTL\" {",
            "    prev = readPathOr \"\" \"" ++ s1Count ++ "\";",
            "    writePath \"" ++ s1Count ++ "\" \"{prev}1\";",
            "    writePath \"" ++ s1Out ++ "\" \"rtl-v1\"",
            "  }.",
            "> stage \"Synthesis\" {",
            "    if exists \"" ++ failFlag ++ "\" then error \"synth-boom\" else writePath \"" ++ s2Out ++ "\" \"netlist-v1\"",
            "  }.",
            "> stage \"Publish\" {",
            "    writePath \"" ++ s3Out ++ "\" \"bit-v1\"",
            "  }."
          ]
  writeSource resumeScript resumeSrc
  writeSource failFlag "fail"
  -- Run 1: Stage 1 commits, Stage 2 fails -> non-zero exit, journal retained
  (ec38a, out38a, err38a) <- runResume [resumeScript]
  expect ("stage-journal run 1 fails at stage 2: " ++ out38a ++ err38a) (ec38a /= ExitSuccess)
  -- Run 2: Remove fail flag, resume -> skips Stage 1 (count stays "1"), completes Stages 2 & 3
  (ecRm, _, _) <- readProcessWithExitCode "rm" ["-f", failFlag] ""
  expect "removed fail flag" (ecRm == ExitSuccess)
  (ec38b, out38b, err38b) <- runResume ["--resume", resumeScript]
  expect ("sol --resume completes remaining stages: " ++ out38b ++ err38b) (ec38b == ExitSuccess)
  expect ("sol --resume reports skipping Generate RTL, got: " ++ show err38b) ("skipping completed stage \"Generate RTL\"" `isInfixOf` err38b)
  c1Runs <- readFile s1Count
  c2Body <- readFile s2Out
  c3Body <- readFile s3Out
  expect ("Stage 1 ran exactly once across initial + resume, got: " ++ show c1Runs) (c1Runs == "1")
  expect ("Stages 2 and 3 wrote expected outputs, got: " ++ show (c2Body, c3Body)) (c2Body == "netlist-v1" && c3Body == "bit-v1")
  -- Run 3: Trigger failure again, modify script, verify --resume refuses stale checkpoint
  writeSource failFlag "fail"
  (ec38c, _, _) <- runResume [resumeScript]
  expect "run 3 fails at stage 2" (ec38c /= ExitSuccess)
  writeSource resumeScript (resumeSrc ++ "# modified\n")
  (ec38d, out38d, err38d) <- runResume ["--resume", resumeScript]
  expect ("sol --resume refuses modified script: " ++ out38d ++ err38d) (ec38d /= ExitSuccess)
  expect ("sol --resume explains script changed, got: " ++ show err38d) ("script source changed" `isInfixOf` err38d)
  -- Result bindings take statement numbers too: the journal must name the
  -- stage that ran, and a skipped stage's result is restored for later ones.
  let boundScript = tmpDir </> "sol_m6_resume_bound.sol"
      boundCount = tmpDir </> "resume_bound.runs"
  writeSource boundScript $ unlines
    [ "cfg = > { name = \"chip\" }."
    , "rtl = > stage \"Generate RTL\" {"
    , "    prev = readPathOr \"\" \"" ++ boundCount ++ "\";"
    , "    _ = writePath \"" ++ boundCount ++ "\" \"{prev}1\";"
    , "    \"{cfg.name}.v\""
    , "  }."
    , "> stage \"Synthesis\" {"
    , "    if exists \"" ++ failFlag ++ "\" then error \"synth-boom\" else print \"synth {rtl}\""
    , "  }."
    ]
  writeSource failFlag "fail"
  (ec38e, _, _) <- runResume [boundScript]
  expect "bound-result run fails at Synthesis" (ec38e /= ExitSuccess)
  _ <- readProcessWithExitCode "rm" ["-f", failFlag] ""
  (ec38f, out38f, err38f) <- runResume ["--resume", boundScript]
  boundRuns <- readFile boundCount
  expect ("sol --resume restores a skipped stage's result: " ++ out38f ++ err38f)
    (ec38f == ExitSuccess && "skipping completed stage \"Generate RTL\"" `isInfixOf` err38f
      && "synth chip.v" `isInfixOf` out38f && boundRuns == "1")

  -- 39. Review fixes (docs/2026-12-03-EFFECTS-IMPLEMENTATION-REVIEW.md, bugs 1-3)
  let checked src = checkEffects impureViewPrimitives <$> parseTops (unlines src)
  -- bug 1: an exit that would have to leave a lambda is refused
  r39a <- checked
    [ "Abort = Effect { stop : String -> Unit }.",
      "main = r = handle Abort.stop s -> exit (0 - 1) in {",
      "  g = fn x -> (perform Abort.stop \"stop\"; x);",
      "  g 5 };",
      "  print \"r={r}\"." ]
  expectMsgs "exit inside a lambda is refused" (effectDiagnostics r39a) ["inside a lambda can exit through a handler of 'Abort'"]
  r39b <- checked
    [ "Abort = Effect { stop : String -> Unit }.",
      "mk : Int -> (Int -> Int) | effect Abort.",
      "mk k = fn x -> (perform Abort.stop \"escaped\"; x + k).",
      "main = r = handle Abort.stop s -> exit (0 - 1) in { f = mk 1; f 5 }; print \"r={r}\"." ]
  expectMsgs "an escaping closure that performs an exiting effect is refused" (effectDiagnostics r39b) ["inside a lambda can exit through a handler of 'Abort'"]
  r39c <- checked
    [ "Abort = Effect { stop : String -> Unit }.",
      "main = e = handle Abort.stop s -> exit (0 - 1) in { h = fn x -> handle Abort.stop t -> Unit in { (perform Abort.stop \"inner\"; x + 1) }; h 4 };",
      "  print \"e={e}\"." ]
  expect ("a lambda that handles the effect itself is accepted: " ++ show (map diagnosticBody (effectDiagnostics r39c))) (null (effectDiagnostics r39c))
  r39d <- checked
    [ "Abort = Effect { stop : String -> Unit }.",
      "main = r = handle Abort.stop s -> Unit in { g = fn x -> (perform Abort.stop \"resume\"; x); g 5 }; print \"r={r}\"." ]
  expect ("a lambda under a resuming handler is accepted: " ++ show (map diagnosticBody (effectDiagnostics r39d))) (null (effectDiagnostics r39d))
  -- bug 2: a lambda's captured local is not a top-level function of the same name
  r39e <- checked
    [ "Log = Effect { info : String -> Unit }.",
      "f : Int -> Int | effect Log.",
      "f x = (perform Log.info \"f\"; x).",
      "apply : (Int -> Int) -> Int -> Int.",
      "apply f x = List.head (List.map (fn n -> f n) [x]).",
      "main = print \"{handle Log.info s -> Unit in { f 1 }} {apply (fn n -> n * 2) 3}\"." ]
  expect ("a captured parameter named like an effectful function is not that function: " ++ show (map diagnosticBody (effectDiagnostics r39e))) (null (effectDiagnostics r39e))
  -- bug 3: callbacks passed to a `| pure` function must be shown pure
  r39f <- checked
    [ "noisy x = (print \"io\"; x).",
      "viaArg : (Int -> Int) -> Int -> Int | pure.",
      "viaArg g x = g x.",
      "main = print \"{viaArg noisy 2}\"." ]
  expectMsgs "a raw-I/O callback to a pure function is refused" (effectDiagnostics r39f) ["declared '| pure': it reaches the impure primitive 'print'"]
  r39g <- checked
    [ "quiet x = x + 1.",
      "viaArg : (Int -> Int) -> Int -> Int | pure.",
      "viaArg g x = g x.",
      "main = r = { op = quiet }; print \"{viaArg r.op 2}\"." ]
  expectMsgs "a callback the checker cannot follow is refused for a pure function" (effectDiagnostics r39g) ["the checker cannot show that it is pure"]
  r39h <- checked
    [ "quiet x = x + 1.",
      "viaArg : (Int -> Int) -> Int -> Int | pure.",
      "viaArg g x = g x.",
      "main = print \"{viaArg quiet 2} {viaArg (fn x -> x * 3) 2}\"." ]
  expect ("pure callbacks to a pure function are accepted: " ++ show (map diagnosticBody (effectDiagnostics r39h))) (null (effectDiagnostics r39h))

  -- 40. Review fixes, bugs 5, 7, 8, 9 and 12
  r40a <- checked
    [ "Res = Coeffect Int.",
      "prov = { acquire = fn _ -> Ok 42, release = fn v -> Ok Unit }.",
      "mk _ = with managed prov as Res in { fn x -> x + get Res }.",
      "main = print \"x\"." ]
  expectMsgs "a function reading a managed coeffect is not returned out of its with" (effectDiagnostics r40a) ["is released when its `with` ends"]
  r40b <- checked
    [ "Res = Coeffect Int.",
      "prov = { acquire = fn _ -> Ok 42, release = fn v -> Ok Unit }.",
      "mk _ = with managed prov as Res in { f = fn x -> x + get Res; f 1 + f 2 }.",
      "main = print \"x\"." ]
  expect ("a managed coeffect read inside its with is accepted: " ++ show (map diagnosticBody (effectDiagnostics r40b))) (null (effectDiagnostics r40b))
  r40c <- checked
    [ "Log = Effect { info : String -> Unit }.",
      "Abort = Effect { stop : String -> Unit }.",
      "step : Int -> Int | effect Log, Abort.",
      "step x = (perform Log.info \"s\"; x).",
      "main = r = handle Log.info m -> Unit | Abort.stop s -> exit (0 - 1) in { step 1 }; print \"{r}\"." ]
  expect ("only the effect whose arm exits is exiting: " ++ show (S.toList (effectExitingEffects r40c))) (effectExitingEffects r40c == S.fromList ["Abort"])
  r40d <- checked [ "main = stage \"A\" { print \"a\" }; stage \"B\" { print \"b\" }." ]
  expectMsgs "two stages in one statement are refused" (effectDiagnostics r40d) ["one statement holds 2 stages"]
  r40e <- checked [ "Tok = Type 1 (Tok Int).", "Key = Coeffect Tok.", "main = print \"x\"." ]
  expectMsgs "a linear coeffect is refused" (effectDiagnostics r40e) ["has the linear type 'Tok'"]
  -- so is one that only holds a linear value, or a request that is still to be
  -- answered; a function or a handle is not one because of what it takes or gives
  forM_ [("List Tok", "List Tok"), ("(Int, Tok)", "(Int, Tok)"), ("Kept", "Kept"), ("List (Reply Int)", "List (Reply Int)")] $ \(ty, named) -> do
    held <- checked [ "Tok = Type 1 (Tok Int).", "Kept = Type (Kept Int Tok).", "Key = Coeffect (" ++ ty ++ ").", "main = print \"x\"." ]
    expectMsgs ("a coeffect that holds a linear value is refused: " ++ ty) (effectDiagnostics held) ["has the linear type '" ++ named ++ "'"]
  forM_ ["Int -> Tok", "Tok -> Int", "Actor Tok", "List Int"] $ \ty -> do
    plain <- checked [ "Tok = Type 1 (Tok Int).", "Key = Coeffect (" ++ ty ++ ").", "main = print \"x\"." ]
    expect ("a coeffect that holds none is accepted: " ++ ty ++ show (map diagnosticBody (effectDiagnostics plain))) (null (effectDiagnostics plain))
  r40f <- checked [ "Key = Type (Key | Other).", "get k = case k of Key -> 1 | Other -> 2.", "main = print \"{get Key}\"." ]
  expect ("a user function named get is called when its argument is not a coeffect: " ++ show (map diagnosticBody (effectDiagnostics r40f))) (null (effectDiagnostics r40f))

  -- 41. Q3 slice: a callback parameter may require a pure callback
  r41a <- checked
    [ "apply2 : (a -> b | pure) -> a -> b.",
      "apply2 f x = f x.",
      "noisy x = (print \"io\"; x).",
      "main = print \"{apply2 noisy 4}\"." ]
  expectMsgs "an impure callback to a pure callback parameter is refused" (effectDiagnostics r41a) ["requires a pure callback: it reaches the impure primitive 'print'"]
  r41b <- checked
    [ "apply2 : (a -> b | pure) -> a -> b.",
      "apply2 f x = f x.",
      "quiet x = x + 1.",
      "main = print \"{apply2 quiet 1} {apply2 (fn x -> x * 2) 3}\"." ]
  expect ("pure callbacks to a pure callback parameter are accepted: " ++ show (map diagnosticBody (effectDiagnostics r41b))) (null (effectDiagnostics r41b))
  -- a callback is as pure as what it leaves to its caller: what it handles and
  -- provides itself does not count, and everything else still does
  let around body = checked
        [ "Ask = Effect { ask : Int -> Int }.",
          "Step = Coeffect Int.",
          "apply2 : (a -> b | pure) -> a -> b.",
          "apply2 f x = f x.",
          "twice : Int -> Int | effect Ask.",
          "twice n = perform Ask.ask n.",
          "loud n = (_ = print \"asked\"; n).",
          "main = (_ = apply2 (fn k -> " ++ body ++ ") 4; Unit)." ]
  forM_
    [ "handle Ask.ask n -> n in { perform Ask.ask k }",
      "handle Ask.ask n -> n in { twice k }",
      "handle Ask.ask n -> n in { apply2 (fn d -> d) (twice k) }",
      "with 3 as Step in { k + (get Step) }" ] $ \body -> do
    settled <- around body
    expect ("a callback that settles its own effects is pure: " ++ body ++ show (map diagnosticBody (effectDiagnostics settled))) (null (effectDiagnostics settled))
  forM_
    [ ("(handle Ask.ask n -> n in { twice k }) + (twice k)", "effect Ask"),
      ("(with 3 as Step in { get Step }) + (get Step)", "coeffect Step"),
      ("handle Ask.ask n -> loud n in { twice k }", "it reaches the impure primitive 'print' via 'loud'") ] $ \(body, why) -> do
    left <- around body
    expectMsgs ("a callback that leaves something is not: " ++ body) (effectDiagnostics left) [why]

  -- 42. Q3 option A: trusted pure, IO, local callbacks
  let checkedTrusting trusted src = checkEffectsTrusting impureViewPrimitives (`elem` trusted) <$> parseTops (unlines src)
      parSrc =
        [ "par : (a -> b | pure) -> a -> b | trusted pure.",
          "par f x = (_ = print \"worker\"; f x)." ]
  r42a <- checked (parSrc ++ ["main = print \"{par (fn x -> x) 1}\"."])
  expectMsgs "trusted pure outside the trust list is refused" (effectDiagnostics r42a) ["allowed only in modules on the trust list"]
  r42b <- checkedTrusting ["par"] (parSrc ++ ["main = print \"{par (fn x -> x) 1}\"."])
  expect ("trusted pure on the trust list is believed: " ++ show (map diagnosticBody (effectDiagnostics r42b))) (null (effectDiagnostics r42b))
  r42c <- checkedTrusting ["par"] (parSrc ++ ["nested x = par (fn y -> y) x.", "main = print \"{par nested 1}\"."])
  expect ("a callback that calls a trusted-pure function is pure: " ++ show (map diagnosticBody (effectDiagnostics r42c))) (null (effectDiagnostics r42c))
  r42d <- checkedTrusting ["par"] (parSrc ++ ["main = print \"{par (fn x -> myself x) 1}\"."])
  expectMsgs "a trusted-pure function still refuses an impure callback" (effectDiagnostics r42d) ["requires a pure callback: it reaches the impure primitive 'myself'"]
  r42e <- checked
    [ "Log = Effect { info : String -> Unit }.",
      "step : Int -> Int | effect Log.",
      "step x = (_ = print \"raw\"; perform Log.info \"s\"; x).",
      "main = handle Log.info m -> Unit in { print \"{step 1}\" }." ]
  expectMsgs "a contract without IO refuses raw I/O" (effectDiagnostics r42e) ["missing effect 'IO': it reaches the impure primitive 'print'"]
  r42f <- checked
    [ "Log = Effect { info : String -> Unit }.",
      "step : Int -> Int | effect Log, IO.",
      "step x = (_ = print \"raw\"; perform Log.info \"s\"; x).",
      "outer : Int -> Int | effect Log.",
      "outer x = step x.",
      "main = handle Log.info m -> Unit in { print \"{step 1}\" }." ]
  expectMsgs "IO is checked through callees that declare it" (effectDiagnostics r42f) ["missing effect 'IO': it calls 'step', which declares IO"]
  r42g <- checked
    [ "Log = Effect { info : String -> Unit }.",
      "step : Int -> Int | effect Log, IO.",
      "step x = (_ = print \"raw\"; perform Log.info \"s\"; x).",
      "helper x = (_ = print \"h\"; x).",
      "cfg : Int -> Int | effect IO.",
      "cfg x = helper x.",
      "main = handle Log.info m -> Unit in { print \"{step 1} {cfg 2}\" }." ]
  expect ("a contract listing IO may do I/O, also through helpers: " ++ show (map diagnosticBody (effectDiagnostics r42g))) (null (effectDiagnostics r42g))
  r42h <- checked
    [ "Dir = Coeffect String.",
      "save : String -> Unit | coeffect Dir.",
      "save s = List.map (fn x -> print x) [get Dir, s].",
      "main = with \"/tmp\" as Dir in { save \"x\" }." ]
  expectMsgs "IO through a callback is found" (effectDiagnostics r42h) ["missing effect 'IO': it reaches the impure primitive 'print'"]
  r42i <- checked [ "IO = Effect { go : Unit -> Unit }.", "main = print \"x\"." ]
  expectMsgs "IO cannot be declared" (effectDiagnostics r42i) ["'IO' is the built-in effect of raw I/O"]
  r42j <- checked [ "f : Int -> Int | effect IO.", "f x = (perform IO.go Unit; x).", "main = print \"{f 1}\"." ]
  expectMsgs "IO cannot be performed" (effectDiagnostics r42j) ["'IO' has no operations"]
  r42k <- checked
    [ "apply2 : (a -> b | pure) -> a -> b.",
      "apply2 f x = f x.",
      "main = marker = fn x -> x + 1; noisy = fn x -> (print \"n\"; x); print \"{apply2 marker 1} {apply2 noisy 2}\"." ]
  expectMsgs "a local bound to a lambda is judged by the lambda" (effectDiagnostics r42k) ["requires a pure callback: it reaches the impure primitive 'print'"]
  expect "the pure local lambda is accepted" (length (effectDiagnostics r42k) == 1)
  r42l <- checked
    [ "apply2 : (a -> b | pure) -> a -> b.",
      "apply2 f x = f x.",
      "wrap : (a -> b | pure) -> a -> b.",
      "wrap g x = apply2 g x.",
      "loose g x = apply2 g x.",
      "main = print \"{wrap (fn x -> x) 1} {loose (fn x -> x) 1}\"." ]
  expectMsgs "a parameter not declared pure is refused at a pure position" (effectDiagnostics r42l) ["the checker cannot show that the local 'g' is pure"]
  expect "a parameter declared pure may be passed on" (length (effectDiagnostics r42l) == 1)

  -- 43. Scripts amendment A (inferred contracts) and B (transparent list
  --     traversals), and functions that handle their callback's effect
  let logSrc =
        [ "Log = Effect { info : String -> Unit }.",
          "OutDir = Coeffect String.",
          "line name = (_ = perform Log.info \"build {name}\"; \"{get OutDir}/{name}.o\").",
          "build name = line name.",
          "buildAll names = List.map build names.",
          "quietly : (Unit -> a | effect Log) -> a .",
          "quietly k = handle Log.info m -> Unit in { k Unit }.",
          "loudly : (Unit -> a | effect Log) -> a .",
          "loudly k = handle Log.info m -> print \"log: {m}\" in { k Unit }." ]
  r43a <- checked (logSrc ++ ["main = r = with \"/out\" as OutDir in { loudly (fn u -> buildAll [\"a\"]) }; print \"{r}\"."])
  expect ("helpers without contracts are inferred and met at the top: " ++ show (map diagnosticBody (effectDiagnostics r43a))) (null (effectDiagnostics r43a))
  expect ("inferred names are recorded: " ++ show (effectInferred r43a)) (S.fromList ["line", "build", "buildAll"] `S.isSubsetOf` effectInferred r43a)
  expect "a function handling its callback's effect needs nothing itself" (S.notMember "loudly" (effectInferred r43a))
  r43b <- checked (logSrc ++ ["main = r = with \"/o\" as OutDir in { build \"a\" }; print r."])
  expectMsgs "an unmet inferred requirement names the chain" (effectDiagnostics r43b) ["in main: missing effect 'Log' (required by 'line' via 'build')"]
  r43c <- parseTops (unlines (logSrc ++ ["main = print \"x\"."]))
  let d43c = effectDiagnostics (checkEffectsIn impureViewPrimitives defaultEffectEnv {envLibrary = (`elem` ["build"])} r43c)
  expectMsgs "a library export needs a declared contract" d43c ["'build' is in a library module and needs a declared contract: it requires coeffect OutDir, effect Log"]
  expect "a script helper does not" (length d43c == 1)
  r43d <- checked
    [ "Stop = Effect { stop : Int -> Int }.",
      "upTo xs = handle Stop.stop v -> exit [v] in { List.map (fn x -> if x > 2 then perform Stop.stop x else x) xs }.",
      "main = print \"{upTo [1, 2, 3]}\"." ]
  expectMsgs "a callback whose handler exits cannot go to List.map" (effectDiagnostics r43d) ["cannot pass a callback that may exit"]
  r43e <- checked
    [ "Log = Effect { info : String -> Unit }.",
      "pureEach : (a -> b | pure) -> List a -> List b .",
      "pureEach f xs = List.map f xs.",
      "main = r = handle Log.info m -> Unit in { pureEach (fn x -> (perform Log.info \"x\"; x)) [1] }; print \"{r}\"." ]
  expectMsgs "a callback declared pure still refuses an effect" (effectDiagnostics r43e) ["cannot pass effectful/coeffectful callback to pure higher-order function 'pureEach'"]
  writeSource (tmpDir </> "handled_sol.sol") (unlines (logSrc ++
    [ "> r = with \"/out\" as OutDir in { loudly (fn u -> buildAll [\"a\", \"b\"]) }; print \"{r}\".",
      "> r = with \"/q\" as OutDir in { quietly (fn u -> build \"c\") }; print r." ]))
  (ec43s, out43s, err43s) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "handled_sol.sol"] ""
  expect ("sol runs inferred helpers, List.map and handling functions: " ++ out43s ++ err43s)
    (ec43s == ExitSuccess && lines out43s == ["log: build a", "log: build b", "[/out/a.o, /out/b.o]", "/q/c.o"])
  -- native, with the handling functions in a used module
  writeSource (tmpDir </> "hlog.fpr") (unlines (take 2 logSrc ++ drop 5 logSrc))
  writeSource (tmpDir </> "handled_native.fpr") (unlines
    [ "H = use \"hlog\".",
      "line name = (_ = perform H.Log.info \"build {name}\"; \"{get H.OutDir}/{name}.o\").",
      "build name = line name.",
      "buildAll names = List.map build names.",
      "main =",
      "  r = with \"/out\" as H.OutDir in { H.loudly (fn u -> buildAll [\"a\", \"b\"]) };",
      "  q = with \"/q\" as H.OutDir in { H.quietly (fn u -> build \"c\") };",
      "  print \"{r} {q}\"." ])
  (ec43b, out43b, err43b) <- readProcessWithExitCode "./fpr" ["build", tmpDir </> "handled_native.fpr", "-o", tmpDir </> "handled_native"] ""
  expect ("native build with a handling function from another module: " ++ out43b ++ err43b) (ec43b == ExitSuccess)
  (ec43r, out43r, err43r) <- readProcessWithExitCode (tmpDir </> "handled_native") [] ""
  expect ("native handling functions run: " ++ show out43r ++ err43r)
    (ec43r == ExitSuccess && lines out43r == ["log: build a", "log: build b", "[/out/a.o, /out/b.o] /q/c.o"])

  -- 44. Numbered Sol execution blocks include result bindings. Reading the
  -- committed value later must not import the producer's capabilities.
  let blockFile = tmpDir </> "block_report.sol"
  writeSource blockFile $ unlines
    [ "Bias = Coeffect Int."
    , "Ask = Effect { bump : Int -> Int }."
    , "step n = perform Ask.bump (n + get Bias)."
    , "answer = > with 10 as Bias in handle Ask.bump n -> n + 1 in { step 2 }."
    , ">! print answer."
    ]
  (blockCode, blockOut, _) <- readProcessWithExitCode "./fpr" ["sol", "--requirements", blockFile] ""
  expect "Sol reports named dependencies per execution block"
    (blockCode == ExitSuccess && dropWhile (/= "Named requirements by execution block:") (lines blockOut) ==
      [ "Named requirements by execution block:"
      , "  statement 1 (`>`)  coeffects: Bias  effects: Ask"
      , "  statement 2 (`>!`)  coeffects: none  effects: none"
      ])
  writeSource blockFile "Bias = Coeffect Int.\nf n = n + get Bias.\n> f 1.\n"
  (missingCode, missingOut, _) <- readProcessWithExitCode "./fpr" ["sol", "--requirements", blockFile] ""
  expect "missing block requirement remains visible on check failure"
    (missingCode /= ExitSuccess && "needs from outside: coeffects Bias" `isInfixOf` missingOut)
  -- A function that handles its callback's effects (the onHost pattern)
  -- discharges them in the block report as an inline `handle` does.
  writeSource blockFile $ unlines
    [ "Bias = Coeffect Int."
    , "Ask = Effect { bump : Int -> Int }."
    , "step n = perform Ask.bump (n + get Bias)."
    , "onAsk : (Unit -> a | effect Ask) -> a ."
    , "onAsk k = handle Ask.bump n -> n + 1 in { k Unit }."
    , ">! with 10 as Bias in { print (onAsk (fn u -> step 2)) }."
    , "stepU : Unit -> Int | coeffect Bias | effect Ask ."
    , "stepU u = step 3."
    , ">! with 10 as Bias in { print (onAsk stepU) }."
    ]
  (handledCode, handledOut, _) <- readProcessWithExitCode "./fpr" ["sol", "--requirements", blockFile] ""
  expect ("a handling function's effects are not needed from outside: " ++ handledOut)
    (handledCode == ExitSuccess && dropWhile (/= "Named requirements by execution block:") (lines handledOut) ==
      [ "Named requirements by execution block:"
      , "  statement 1 (`>!`)  coeffects: Bias  effects: Ask"
      , "  statement 2 (`>!`)  coeffects: Bias  effects: Ask"
      ])

  -- 45. The profile gate (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md):
  -- named effects are a feature a file opts into on its profile line. These
  -- files are written as they are (writeFile, not writeSource).
  let gateDir = tmpDir </> "gate"
      parseWith defaults src = parse (programWith defaults) "<gate>" src
      parses defaults src = either (const False) (const True) (parseWith defaults src)
      refusedWith defaults src needle = either ((needle `isInfixOf`) . errorBundlePretty) (const False) (parseWith defaults src)
      needsFeature = "is effect syntax, which needs the effects feature"
      compileCheck extra file = readProcessWithExitCode "./fpr" (["compile", "--system=posix", "--check-only"] ++ extra ++ [file, "/dev/null"]) ""
  createDirectoryIfMissing True gateDir
  -- the line: one language profile, then features
  expect "profile line with a feature parses" (parses [] "profile base, effects.\nmain = print 1.\n")
  expect "unsafe module line with a feature parses" (parses [] "unsafe base, effects.\nmain = print 1.\n")
  expect "a feature is not a profile" (refusedWith [] "profile effects.\nmain = print 1.\n" "is a feature, not a language profile")
  expect "an unknown feature is refused by name" (refusedWith [] "profile base, effectz.\nmain = print 1.\n" "unknown feature `effectz`")
  -- with the feature off, the effect words are ordinary names
  expect "get, exit, perform, stage and effect are identifiers without the feature"
    (parses [] "get : Int -> Int .\nget n = n + 1.\nexit n = n * 2.\nperform effect = effect + 1.\nmain = stage = 4; print \"{get 1} {exit 2} {perform 3} {stage}\".\n")
  -- gated syntax without the feature names itself
  mapM_ (\(what, src) -> expect ("`" ++ what ++ "` needs the feature") (refusedWith [] src ("`" ++ what ++ "` " ++ needsFeature)))
    [ ("coeffect", "coeffect Bias : Int.\nmain = print 1.\n"),
      ("effect", "effect Log { info : String -> Unit }.\nmain = print 1.\n"),
      ("Coeffect", "Bias = Coeffect Int.\nmain = print 1.\n"),
      ("Effect", "Log = Effect { info : String -> Unit }.\nmain = print 1.\n"),
      ("with", "main = print (with 3 as Bias in { 1 }).\n"),
      ("handle", "main = print (handle Log.info s -> 1 in { 2 }).\n"),
      ("| coeffect", "f : Int -> Int | coeffect Bias .\nf n = n.\nmain = print 1.\n"),
      ("| effect", "f : Int -> Int | effect Log .\nf n = n.\nmain = print 1.\n") ]
  expect "`| pure`, `| trusted pure` and `| effect IO` are not gated"
    (parses [] "f : Int -> Int | pure .\nf n = n.\ng : Int -> Unit | effect IO .\ng n = print n.\nh : Int -> Int | trusted pure .\nh n = n.\nmain = g (f 1).\n")
  -- the `Name = Former` declarations and the keyword ones are the same
  -- declarations (docs/2026-12-04-EFFECT-DECLARATION-SYNTAX.md)
  oldForm <- parseTops "coeffect Bias : List Int.\neffect Log { info : String -> Unit, level : Int }.\n"
  newForm <- parseTops "Bias = Coeffect List Int.\nLog = Effect { info : String -> Unit, level : Int }.\n"
  expect "both declaration forms parse to the same declarations" (hashAST oldForm == hashAST newForm)
  -- a project default serves a file with no line; the file's own line wins
  let gatedSrc = "coeffect Bias : Int.\nf n = n + get Bias.\nmain = print (with 3 as Bias in { f 1 }).\n"
  expect "a default turns the feature on for a file that says nothing" (parses ["effects"] gatedSrc)
  expect "the file's own line wins over the default" (refusedWith ["effects"] ("profile base.\n" ++ gatedSrc) needsFeature)
  expect "a default the file relied on is recorded"
    (either (const False) (\ts -> not (null [() | TSig "$profile" (_, TCon "$default" _) _ <- ts])) (parseWith ["effects"] gatedSrc))
  expect "a file with no effect syntax parses the same under any default"
    (either (const False) (\ts -> null [() | TSig "$profile" _ _ <- ts]) (parseWith ["effects"] "main = print 1.\n"))
  -- the manifest: `[project] profile = "base, effects"`
  let projDir = gateDir </> "proj"
      manifest profileLine = unlines (["manifest = 1", "", "[project]", "name = \"gated\"", "version = \"0.1.0\"", "kind = \"cli\"", "entry = \"main.fpr\""] ++ profileLine ++ ["", "[toolchain]", "fpr = \"0.12.0\""])
  createDirectoryIfMissing True projDir
  writeFile (projDir </> "fpr.toml") (manifest ["profile = \"base, effects\""])
  writeFile (projDir </> "main.fpr") gatedSrc
  writeFile (projDir </> "off.fpr") ("profile base.\n" ++ gatedSrc)
  (ecP1, outP1, errP1) <- compileCheck [] (projDir </> "main.fpr")
  expect ("the manifest default serves a file with no line: " ++ outP1 ++ errP1) (ecP1 == ExitSuccess)
  (ecP2, outP2, errP2) <- compileCheck [] (projDir </> "off.fpr")
  expect "the file wins over the manifest" (ecP2 /= ExitSuccess && needsFeature `isInfixOf` (outP2 ++ errP2))
  -- outside a project: the command line serves a file that says nothing
  writeFile (gateDir </> "bare.fpr") gatedSrc
  (ecF0, outF0, errF0) <- compileCheck [] (gateDir </> "bare.fpr")
  expect "no line, no project, no flag: off" (ecF0 /= ExitSuccess && needsFeature `isInfixOf` (outF0 ++ errF0))
  (ecF1, outF1, errF1) <- compileCheck ["--profile=base,effects"] (gateDir </> "bare.fpr")
  expect ("--profile=base,effects serves a file that says nothing: " ++ outF1 ++ errF1) (ecF1 == ExitSuccess)
  writeFile (gateDir </> "plain.fpr") "profile base.\nmain = print 1.\n"
  (ecF2, outF2, errF2) <- compileCheck ["--profile=base,effects"] (gateDir </> "plain.fpr")
  expect ("the flag may not add a feature the file's line leaves out: " ++ outF2 ++ errF2)
    (ecF2 /= ExitSuccess && "does not list `effects`" `isInfixOf` (outF2 ++ errF2))
  -- the import boundary: a plain file may use a module that has the feature,
  -- its pure names, its IO names and names that handle their own effects;
  -- a name that needs a named effect or coeffect needs the feature here too
  writeFile (gateDir </> "lib.fpr") (unlines
    [ "profile base, effects.",
      "effect Log { info : String -> Unit }.",
      "coeffect Bias : Int.",
      "double : Int -> Int | pure .",
      "double n = n * 2.",
      "shout : String -> Unit | effect IO .",
      "shout s = print s.",
      "note : String -> Unit | effect Log .",
      "note s = perform Log.info s.",
      "biased : Int -> Int | coeffect Bias .",
      "biased n = n + get Bias.",
      "quiet : Int -> Int .",
      "quiet n = r = handle Log.info s -> print \"log: {s}\" in { _ = note \"x\"; n }; with 5 as Bias in { biased r }.",
      "onLog : (Unit -> a | effect Log) -> a .",
      "onLog k = handle Log.info s -> print \"log: {s}\" in { k Unit }." ])
  writeFile (gateDir </> "ok.fpr") "L = use \"lib\".\nmain = _ = L.shout \"hi\"; print \"{L.double 2} {L.quiet 1}\".\n"
  (ecB1, outB1, errB1) <- readProcessWithExitCode "./fpr" ["run", gateDir </> "ok.fpr"] ""
  expect ("a plain file uses an effects module's pure, IO and self-handling names: " ++ outB1 ++ errB1)
    (ecB1 == ExitSuccess && lines outB1 == ["hi", "log: x", "4 6"])
  writeFile (gateDir </> "bad.fpr") "L = use \"lib\".\nhelper s = L.note s.\nmain = _ = helper \"a\"; _ = L.onLog (fn _ -> 1); print (L.biased 1).\n"
  (ecB2, outB2, errB2) <- compileCheck [] (gateDir </> "bad.fpr")
  let badOut = outB2 ++ errB2
  expect ("a plain file may not use names that need named effects: " ++ badOut)
    (ecB2 /= ExitSuccess && all (`isInfixOf` badOut) ["'note'", "'onLog'", "'biased'", "this file needs the effects feature"])
  -- Sol opts in like every other profile (v1 goal amendment 8 Dec 2026 §1.2,
  -- reversing the 4 December "Sol has effects by default"): a script,
  -- `profile sol.` and `sol -e` have no named effects without the line
  let solSrc = "coeffect Bias : Int.\nf n = n + get Bias.\n> print (with 3 as Bias in { f 1 }).\n"
  expect "a .sol source without the line refuses effect syntax" (either ((needsFeature `isInfixOf`) . errorBundlePretty) (const False) (parse (programWith []) "script.sol" solSrc))
  expect "`profile sol.` has no effects" (refusedWith [] ("profile sol.\n" ++ solSrc) needsFeature)
  expect "`profile sol, effects.` has effects" (parses [] ("profile sol, effects.\n" ++ solSrc))
  expect "a .sol source with `profile sol, effects.` parses effect syntax" (either (const False) (const True) (parse (programWith []) "script.sol" ("profile sol, effects.\n" ++ solSrc)))
  expect "a .sol source that declares `profile base.` does not" (either ((needsFeature `isInfixOf`) . errorBundlePretty) (const False) (parse (programWith []) "script.sol" ("profile base.\n" ++ solSrc)))
  writeFile (gateDir </> "lib.sol") (unlines
    [ "profile sol, effects.",
      "effect Log { info : String -> Unit }.",
      "double n = n * 2.",
      "note : String -> Unit | effect Log .",
      "note s = perform Log.info s.",
      "quiet n = handle Log.info s -> print \"log: {s}\" in { _ = note \"x\"; n }." ])
  writeFile (gateDir </> "ok.sol") "profile sol, effects.\nL = use \"lib\".\nhelper s = L.note s.\n> print \"{L.double 2} {L.quiet 1}\".\n> handle L.Log.info s -> print \"got {s}\" in { helper \"a\" }.\n"
  (ecS1, outS1, errS1) <- readProcessWithExitCode "./fpr" ["sol", gateDir </> "ok.sol"] ""
  expect ("Sol scripts and modules with the line use effects: " ++ outS1 ++ errS1)
    (ecS1 == ExitSuccess && all (`isInfixOf` outS1) ["4 1", "got a"])
  writeFile (gateDir </> "plainuse.sol") "L = use \"lib\".\n> print \"{L.double 2} {L.quiet 1}\".\n"
  (ecS4, outS4, errS4) <- readProcessWithExitCode "./fpr" ["sol", gateDir </> "plainuse.sol"] ""
  expect ("a Sol script without the line may use an effects module's other names: " ++ outS4 ++ errS4)
    (ecS4 == ExitSuccess && "4 1" `isInfixOf` outS4)
  writeFile (gateDir </> "plainbad.sol") "L = use \"lib\".\nhelper s = L.note s.\n> helper \"a\".\n"
  (ecS5, outS5, errS5) <- readProcessWithExitCode "./fpr" ["sol", gateDir </> "plainbad.sol"] ""
  expect ("a Sol script without the line may not use a name that needs a named effect: " ++ outS5 ++ errS5)
    (ecS5 /= ExitSuccess && all (`isInfixOf` (outS5 ++ errS5)) ["this file needs the effects feature", "profile sol, effects."])
  (ecS2, outS2, errS2) <- readProcessWithExitCode "./fpr" ["sol", "-e", "profile sol, effects. coeffect Bias : Int. f n = n + get Bias. > print (with 3 as Bias in { f 1 })."] ""
  expect ("sol -e with the line has effects: " ++ outS2 ++ errS2) (ecS2 == ExitSuccess && "4" `isInfixOf` outS2)
  (ecS6, outS6, errS6) <- readProcessWithExitCode "./fpr" ["sol", "-e", "print (with 3 as Bias in { 1 })."] ""
  expect ("sol -e without the line has no effects: " ++ outS6 ++ errS6) (ecS6 /= ExitSuccess && needsFeature `isInfixOf` (outS6 ++ errS6))
  -- an .fpr module a Sol script uses still opts in
  writeFile (gateDir </> "plainmod.fpr") "effect Log { info : String -> Unit }.\nnote s = perform Log.info s.\n"
  writeFile (gateDir </> "usesplain.sol") "M = use \"plainmod.fpr\".\n> print 1.\n"
  (ecS3, outS3, errS3) <- readProcessWithExitCode "./fpr" ["sol", gateDir </> "usesplain.sol"] ""
  expect ("an .fpr module used from Sol still needs the line: " ++ outS3 ++ errS3)
    (ecS3 /= ExitSuccess && needsFeature `isInfixOf` (outS3 ++ errS3))
  -- the tree's own effect modules carry the line
  (ecT1, outT1, errT1) <- compileCheck ["--lib"] "std/effect.fpr"
  expect ("std/effect.fpr checks: " ++ outT1 ++ errT1) (ecT1 == ExitSuccess)
  (ecT2, outT2, errT2) <- readProcessWithExitCode "./fpr" ["sol", "--check", "sol/lib/ops.sol"] ""
  expect ("sol/lib/ops.sol checks: " ++ outT2 ++ errT2) (ecT2 == ExitSuccess)

  -- 46. Capabilities (docs/2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md):
  -- a coeffect whose type is a capability type is a permission the run was
  -- granted and that is handed down, never inferred and never kept.
  let capDir = tmpDir </> "cap"
      sol args = readProcessWithExitCode "./fpr" ("sol" : args) ""
      echoSpec = "(ProcessSpec [\"echo\", s] \"\" [] \"\" 5000)"
  createDirectoryIfMissing True capDir
  -- the feature: a Sol script opts in (`profile sol, effects, capabilities.`);
  -- `-capabilities` takes it away; it needs effects
  expect "`profile sol, -capabilities.` parses" (parses [] "profile sol, -capabilities.\n> print 1.\n")
  expect "`profile base, effects, capabilities.` parses" (parses [] "profile base, effects, capabilities.\nmain = print 1.\n")
  expect "an unknown feature after `-` is refused" (refusedWith [] "profile sol, -capabilitiez.\n> print 1.\n" "unknown feature `capabilitiez`")
  expect "`profile sol, -effects.` turns the effect syntax off" (refusedWith [] "profile sol, -effects.\nBias = Coeffect Int.\n" needsFeature)
  -- run: a derivation fails without the grant and names the flag; with the
  -- grant the token-taking primitive acts on what the token names, and only
  -- on that
  let capScript = unlines
        [ "Echo = Coeffect Cap.Proc."
        , "say : String -> Result ProcessResult String | coeffect Echo ."
        , "say s = Proc.runWith (get Echo) " ++ echoSpec ++ "."
        , ">! case Cap.proc (Cap.root Unit) \"echo\" of"
        , "     Err why -> print \"no: {why}\""
        , "   | Ok c -> with c as Echo in { case say \"hi\" of Ok (ProcessResult code out err) -> print \"ran {out}\" | Err e -> print \"err {e}\" }."
        , ">! case Cap.proc (Cap.root Unit) \"echo\" of"
        , "     Err why -> print \"no: {why}\""
        , "   | Ok c -> case Proc.runWith c (ProcessSpec [\"ls\"] \"\" [] \"\" 5000) of Ok _ -> print \"ran ls\" | Err e -> print \"refused: {e}\"."
        ]
  writeSource (capDir </> "run.sol") capScript
  (ecC1, outC1, errC1) <- sol [capDir </> "run.sol"]
  expect ("with nothing granted a derivation fails and names the flag: " ++ outC1 ++ errC1)
    (ecC1 == ExitSuccess && "--allow proc=echo" `isInfixOf` outC1 && not ("ran hi" `isInfixOf` outC1))
  (ecC2, outC2, errC2) <- sol ["--allow", "proc=echo", capDir </> "run.sol"]
  expect ("a granted capability runs its executable and no other: " ++ outC2 ++ errC2)
    (ecC2 == ExitSuccess && "ran hi" `isInfixOf` outC2 && "refused: this capability is for running echo, not ls" `isInfixOf` outC2)
  (ecC3, outC3, errC3) <- sol ["--allow", "bogus=1", capDir </> "run.sol"]
  expect ("a grant of an unknown kind is refused: " ++ outC3 ++ errC3) (ecC3 /= ExitSuccess && "KIND=VALUE" `isInfixOf` (outC3 ++ errC3))
  -- files: writes stay under the prefix, a narrower prefix cannot be left,
  -- a read-only capability does not write
  writeFile (capDir </> "src.txt") "data\n"
  createDirectoryIfMissing True (capDir </> "out" </> "inner")
  writeSource (capDir </> "fs.sol") (unlines
    [ "show r = case r of Ok n -> \"ok\" | Err _ -> \"refused\"."
    , ">! case Cap.fs (Cap.root Unit) \"" ++ capDir </> "out" ++ "\" of"
    , "     Err why -> print \"no: {why}\""
    , "   | Ok out -> ("
    , "       _ = print \"inside {show (Fs.copyWith out \"" ++ capDir </> "src.txt" ++ "\" \"" ++ capDir </> "out" </> "a.txt" ++ "\" 4096)}\";"
    , "       _ = print \"outside {show (Fs.copyWith out \"" ++ capDir </> "src.txt" ++ "\" \"" ++ capDir </> "b.txt" ++ "\" 4096)}\";"
    , "       _ = print \"dotdot {show (Fs.copyWith out \"" ++ capDir </> "src.txt" ++ "\" \"" ++ capDir </> "out" </> ".." </> "c.txt" ++ "\" 4096)}\";"
    , "       _ = print \"readonly {show (Fs.copyWith (Cap.readOnly out) \"" ++ capDir </> "src.txt" ++ "\" \"" ++ capDir </> "out" </> "d.txt" ++ "\" 4096)}\";"
    , "       _ = print (case Cap.under \"../elsewhere\" out of Ok _ -> \"under widened\" | Err _ -> \"under kept\");"
    , "       print (case Cap.under \"inner\" out of Ok _ -> \"under narrowed\" | Err _ -> \"under failed\"))."
    , ">! print (case Cap.fs (Cap.root Unit) \"" ++ capDir ++ "\" of Ok _ -> \"parent granted\" | Err _ -> \"parent not granted\")."
    ])
  (ecC4, outC4, errC4) <- sol ["--allow", "fs=" ++ (capDir </> "out"), capDir </> "fs.sol"]
  expect ("a file capability writes only under its prefix: " ++ outC4 ++ errC4)
    (ecC4 == ExitSuccess && all (`isInfixOf` outC4) ["inside ok", "outside refused", "dotdot refused", "readonly refused", "under kept", "under narrowed", "parent not granted"])
  -- net: a capability for one host, narrowed to one port, checked against the URL
  writeSource (capDir </> "net.sol") (unlines
    [ "req url = HttpRequest \"GET\" url [] (Bytes.empty Unit)."
    , "opts = HttpOptions 200 1024 1024 NoRedirect \"\" []."
    , "why r = case r of Ok _ -> \"sent\" | Err (HttpError _ _ m) -> m."
    , ">! case Cap.net (Cap.root Unit) \"127.0.0.1\" of"
    , "     Err e -> print \"no: {e}\""
    , "   | Ok host -> ("
    , "       _ = print \"other: {why (Http.requestWith host opts (req \"http://example.invalid/\"))}\";"
    , "       case Cap.port 9 host of Err e -> print e | Ok p -> print \"port: {why (Http.requestWith p opts (req \"http://127.0.0.1:10/\"))}\")."
    , ">! print (case Cap.net (Cap.root Unit) \"example.invalid\" of Ok _ -> \"granted\" | Err _ -> \"not granted\")."
    ])
  (ecC5, outC5, errC5) <- sol ["--allow", "net=127.0.0.1", capDir </> "net.sol"]
  expect ("a network capability reaches only its host and port: " ++ outC5 ++ errC5)
    (ecC5 == ExitSuccess && all (`isInfixOf` outC5) ["other: this capability is for 127.0.0.1, not example.invalid", "port: this capability is for port 9 of 127.0.0.1, not 10", "not granted"])
  -- --sandbox: a primitive that has a token-taking form acts only through it
  writeSource (capDir </> "free.sol") ">! print (case Proc.runNow (ProcessSpec [\"echo\", \"x\"] \"\" [] \"\" 5000) of Ok _ -> \"ran\" | Err e -> e).\n"
  (ecC6, outC6, _) <- sol [capDir </> "free.sol"]
  expect "a token-free primitive still runs (migration phase C0)" (ecC6 == ExitSuccess && "ran" `isInfixOf` outC6)
  (ecC7, outC7, errC7) <- sol ["--sandbox", capDir </> "free.sol"]
  expect ("--sandbox refuses a token-free primitive: " ++ outC7 ++ errC7) (ecC7 /= ExitSuccess && "use Proc.runWith" `isInfixOf` (outC7 ++ errC7))
  (ecC8, outC8, errC8) <- sol ["--sandbox", "--allow", "proc=echo", capDir </> "run.sol"]
  expect ("--sandbox runs the token-taking form: " ++ outC8 ++ errC8) (ecC8 == ExitSuccess && "ran hi" `isInfixOf` outC8)
  -- [grants] in fpr.toml gives a project's script its root; the command
  -- line replaces it, and --sandbox ignores it
  let grantProj = capDir </> "proj"
  createDirectoryIfMissing True (grantProj </> "tools")
  writeFile (grantProj </> "fpr.toml") (unlines
    [ "manifest = 1", "", "[project]", "name = \"granted\"", "version = \"0.1.0\"", "kind = \"sol\"", "entry = \"tools/run.sol\"", ""
    , "[toolchain]", "fpr = \"0.12.0\"", "", "[grants]", "\"tools/run.sol\" = [\"proc=echo\"]  # what this script may reach" ])
  writeSource (grantProj </> "tools" </> "run.sol") capScript
  (ecC9, outC9, errC9) <- sol [grantProj </> "tools" </> "run.sol"]
  expect ("[grants] in fpr.toml grants the script: " ++ outC9 ++ errC9) (ecC9 == ExitSuccess && "ran hi" `isInfixOf` outC9)
  (ecC10, outC10, _) <- sol ["--sandbox", grantProj </> "tools" </> "run.sol"]
  expect "--sandbox ignores [grants]" (ecC10 == ExitSuccess && not ("ran hi" `isInfixOf` outC10))
  (ecC11, outC11, _) <- sol ["--allow", "proc=ls", grantProj </> "tools" </> "run.sol"]
  expect "--allow replaces [grants]" (ecC11 == ExitSuccess && not ("ran hi" `isInfixOf` outC11))
  writeFile (grantProj </> "fpr.toml") (unlines
    [ "manifest = 1", "", "[project]", "name = \"granted\"", "version = \"0.1.0\"", "kind = \"sol\"", "entry = \"tools/run.sol\"", ""
    , "[toolchain]", "fpr = \"0.12.0\"", "", "[grants]", "\"tools/run.sol\" = [\"everything\"]" ])
  (ecC12, outC12, errC12) <- sol [grantProj </> "tools" </> "run.sol"]
  expect ("a malformed grant in fpr.toml is refused: " ++ outC12 ++ errC12) (ecC12 /= ExitSuccess && "KIND=VALUE" `isInfixOf` (outC12 ++ errC12))
  -- the checker's rules
  let capErrs src = do
        writeSource (capDir </> "rule.sol") src
        (code, out, err) <- sol ["--check", capDir </> "rule.sol"]
        pure (code, out ++ err)
      capDecl = "Echo = Coeffect Cap.Proc.\nsay : String -> Result ProcessResult String | coeffect Echo .\nsay s = Proc.runWith (get Echo) " ++ echoSpec ++ ".\n"
      refusedRule label src needle = do
        (code, out) <- capErrs src
        expect (label ++ ": " ++ out) (code /= ExitSuccess && needle `isInfixOf` out)
  (ecR0, outR0) <- capErrs (capDecl ++ "greet : String -> Result ProcessResult String | coeffect Echo .\ngreet s = say s.\n")
  expect ("a declared capability requirement passes: " ++ outR0) (ecR0 == ExitSuccess)
  refusedRule "a capability is never inferred" (capDecl ++ "helper s = say s.\n")
    "'helper' needs capability 'Echo' (via 'say') but does not declare it"
  (ecR1, outR1) <- capErrs "Bias = Coeffect Int.\nf n = n + get Bias.\ng n = f n.\n> with 1 as Bias in { print (g 1) }.\n"
  expect ("other coeffects are still inferred: " ++ outR1) (ecR1 == ExitSuccess)
  refusedRule "a function does not read the root" "sneaky u = Cap.proc (Cap.root Unit) \"rm\".\n" "'sneaky' reads `Cap.root`"
  refusedRule "a token is not written by hand" "fake u = CapProcToken 1.\n" "builds a capability by hand"
  refusedRule "a capability is not a field" "Bag = Type (Bag Cap.Proc Int).\n" "type 'Bag' has a capability field"
  refusedRule "a capability coeffect is the capability itself" "Many = Coeffect List Cap.Proc.\n" "holds a capability inside another type"
  refusedRule "a function does not return a capability" "give : Cap.Proc -> Cap.Proc .\ngive c = c.\n" "'give' returns a capability"
  refusedRule "a capability does not leave its `with`"
    (capDecl ++ ">! case Cap.proc (Cap.root Unit) \"echo\" of Err why -> print why | Ok c -> (k = with c as Echo in { fn s -> say s }; print 1).\n")
    "the capability 'Echo' is provided for this `with` only"
  -- the report lists what a script declares, derives and still does without
  (ecQ1, outQ1, _) <- sol ["--requirements", capDir </> "run.sol"]
  expect ("--requirements lists capabilities: " ++ outQ1)
    (ecQ1 == ExitSuccess && all (`isInfixOf` outQ1) ["Capabilities:", "Echo : Cap.Proc", "process echo  (statement 1)"])
  (ecQ2, outQ2, _) <- sol ["--requirements", capDir </> "free.sol"]
  expect ("--requirements lists token-free primitives: " ++ outQ2) (ecQ2 == ExitSuccess && "Proc.runNow  in statement 1  -> Proc.runWith" `isInfixOf` outQ2)
  writeFile (capDir </> "off.sol") ("profile sol, -capabilities.\n" ++ ">! print (case Proc.runNow (ProcessSpec [\"echo\", \"x\"] \"\" [] \"\" 5000) of Ok _ -> \"ran\" | Err e -> e).\n")
  (ecQ3, outQ3, _) <- sol ["--requirements", capDir </> "off.sol"]
  expect ("`-capabilities` is reported as off: " ++ outQ3) (ecQ3 == ExitSuccess && "capabilities are off for this file" `isInfixOf` outQ3)
  (ecQ4, outQ4, errQ4) <- sol ["--allow", "proc=echo", "--allow=fs=/tmp", "--check", "sol/examples/capabilities.sol"]
  expect ("the capabilities example checks: " ++ outQ4 ++ errQ4) (ecQ4 == ExitSuccess)
  -- a token form is as immediate as the operation it guards: refused in a
  -- `>` statement before anything runs, not by a panic when reached
  writeSource (capDir </> "txn.sol") ("> print \"first\".\n> case Cap.proc (Cap.root Unit) \"echo\" of Err why -> print why | Ok c -> print (case Proc.runWith c (ProcessSpec [\"echo\", \"x\"] \"\" [] \"\" 5000) of Ok _ -> \"ran\" | Err e -> e).\n")
  (ecQ5, outQ5, errQ5) <- sol ["--allow", "proc=echo", capDir </> "txn.sol"]
  expect ("a token form is refused in a `>` statement: " ++ outQ5 ++ errQ5)
    (ecQ5 /= ExitSuccess && "reaches immediate operation(s) Proc.runWith" `isInfixOf` (outQ5 ++ errQ5) && not ("first" `isInfixOf` outQ5))

  -- 47. Mutation classes, stage 1
  -- (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, section 12): an effect
  -- operation declares how its change lands, a handler may not do more than
  -- the declaration says, and a `>` statement may observe.
  let mutDir = tmpDir </> "mut"
      mutCheck src = do
        writeSource (mutDir </> "rule.sol") src
        (code, out, err) <- sol ["--check", mutDir </> "rule.sol"]
        pure (code, out ++ err)
      mutRefused label src needle = do
        (code, out) <- mutCheck src
        expect (label ++ ": " ++ out) (code /= ExitSuccess && needle `isInfixOf` out)
      gitEffect = unlines
        [ "Git = Effect {"
        , "  status : Unit -> String | observe,"
        , "  note : String -> Unit | txn,"
        , "  add : String -> Unit | compensable (unstage),"
        , "  unstage : String -> Unit,"
        , "  push : String -> Result Unit String | irreversible"
        , "}."
        ]
  createDirectoryIfMissing True mutDir
  -- the clause parses in both forms and is a declaration of its own, so an
  -- effect without one is the declaration it was
  expect "a class clause parses in the former form" (parses ["effects"] gitEffect)
  expect "a class clause parses in the keyword form" (parses ["effects"] "effect Git { status : Unit -> String | observe, push : String -> Unit }.\n")
  let isSig t = case t of TSig {} -> True; _ -> False
  classTops <- parseTops "Git = Effect { status : Unit -> String | observe, push : String -> Unit }.\n"
  expect "the classes are a separate declaration"
    (case [t | t <- classTops, not (isSig t)] of
       [TEffect "Git" [("status", _), ("push", _)], TOpClass "Git" [("status", MObserve)]] -> True
       _ -> False)
  plainTops <- parseTops "Git = Effect { push : String -> Unit }.\n"
  expect "an effect with no class clause has no class declaration"
    (case [t | t <- plainTops, not (isSig t)] of [TEffect "Git" _] -> True; _ -> False)
  expect "an unknown class is refused" (refusedWith ["effects"] "Git = Effect { push : String -> Unit | sometimes }.\n" "a mutation class")
  expect "the class words stay ordinary names" (parses ["effects"] "observe x = x + 1.\ntxn = 2.\n> print (observe txn).\n")
  -- declaration rules
  mutRefused "a deferred operation returns Deferred"
    "Git = Effect { later : String -> Unit | deferred }.\n" "is declared deferred but returns 'Unit'"
  (ecM1, outM1) <- mutCheck "Git = Effect { later : String -> Deferred String | deferred }.\n"
  expect ("a deferred operation that returns Deferred is accepted: " ++ outM1) (ecM1 == ExitSuccess)
  mutRefused "an inverse is an operation of the effect"
    "Git = Effect { add : String -> Unit | compensable (gone) }.\n" "is compensable by 'gone', which is not an operation of 'Git'"
  mutRefused "an inverse takes the same argument and returns Unit"
    "Git = Effect { add : String -> Unit | compensable (undo), undo : Int -> Unit }.\n" "the inverse takes the operation's first argument and returns Unit"
  mutRefused "an inverse is not itself compensable"
    "Git = Effect { add : String -> Unit | compensable (undo), undo : String -> Unit | compensable (add) }.\n" "which is itself compensable"
  -- the handler rule (the table of 12.2)
  -- every handler below is complete: `arms` replaces the default arm of the
  -- operations it names
  let defaults =
        [ ("status", "Git.status u -> \"s\""), ("note", "Git.note s -> Unit"), ("add", "Git.add s -> Unit")
        , ("unstage", "Git.unstage s -> Unit"), ("push", "Git.push r -> Ok Unit") ]
      armsWith arms = intercalate " | " [maybe d id (lookup op arms) | (op, d) <- defaults]
      handled mark arms = gitEffect ++ mark ++ " print (handle " ++ armsWith arms ++ " in { 1 }).\n"
  (ecM2, outM2) <- mutCheck (handled ">" [("status", "Git.status u -> readNow \"m.txt\""), ("note", "Git.note s -> writePath \"n.txt\" s")])
  expect ("handlers within their classes are accepted: " ++ outM2) (ecM2 == ExitSuccess)
  mutRefused "an observe operation is not implemented by a write"
    (handled ">" [("status", "Git.status u -> (_ = writePath \"n.txt\" \"x\"; \"s\")")]) "the handler of 'Git.status' reaches writePath (txn): the operation is declared observe"
  mutRefused "a txn operation is not implemented by an immediate write"
    (handled ">!" [("note", "Git.note s -> appendNow \"n.txt\" s")]) "the handler of 'Git.note' reaches appendNow (irreversible): the operation is declared txn"
  mutRefused "a txn operation is not implemented by an observation"
    (handled ">" [("note", "Git.note s -> (_ = readNow \"m.txt\"; Unit)")]) "reaches readNow (observe)"
  mutRefused "a compensable operation is not implemented by irreversible code"
    (handled ">!" [("add", "Git.add s -> writeNow \"n.txt\" s")]) "the handler of 'Git.add' reaches writeNow (irreversible)"
  mutRefused "the rule follows a handler through a function"
    (gitEffect ++ "look : Unit -> String .\nlook u = (_ = writePath \"n.txt\" \"x\"; \"s\").\n" ++ drop (length gitEffect) (handled ">" [("status", "Git.status u -> look u")])) "reaches writePath (txn)"
  mutRefused "a handler that performs another operation takes its class"
    (gitEffect ++ "viaPush : Unit -> String | effect Git .\nviaPush u = (_ = perform Git.push \"o\"; \"s\").\n" ++ drop (length gitEffect) (handled ">" [("status", "Git.status u -> viaPush u")]))
    "the handler of 'Git.status' reaches Git.push (irreversible)"
  (ecM3, outM3) <- mutCheck (handled ">!" [("push", "Git.push r -> (_ = writeNow \"n.txt\" r; Ok Unit)"), ("unstage", "Git.unstage s -> writeNow \"n.txt\" s")])
  expect ("an irreversible operation, declared or by default, takes any handler: " ++ outM3) (ecM3 == ExitSuccess)
  -- the statement rule: an observation is allowed in `>`, a change is not
  writeFile (mutDir </> "m.txt") "seen\n"
  writeSource (mutDir </> "observe.sol") ("> print (readNow \"" ++ (mutDir </> "m.txt") ++ "\").\n")
  (ecM4, outM4, errM4) <- sol [mutDir </> "observe.sol"]
  expect ("a `>` statement may observe: " ++ outM4 ++ errM4) (ecM4 == ExitSuccess && "seen" `isInfixOf` outM4 && not ("NOT atomic" `isInfixOf` errM4))
  writeSource (mutDir </> "change.sol") ("> writeNow \"" ++ (mutDir </> "w.txt") ++ "\" \"x\".\n")
  (ecM5, outM5, errM5) <- sol [mutDir </> "change.sol"]
  expect ("a `>` statement may not change the world now: " ++ outM5 ++ errM5) (ecM5 /= ExitSuccess && "reaches immediate operation(s) writeNow" `isInfixOf` (outM5 ++ errM5))
  writeSource (mutDir </> "env.sol") "> Env.set \"FPR_MUT\" \"1\".\n"
  (ecM6, outM6, errM6) <- sol [mutDir </> "env.sol"]
  -- (stage 1 refused this; since stage 3 the runtime keeps its inverse)
  expect ("a compensable primitive is allowed in `>`: " ++ outM6 ++ errM6) (ecM6 == ExitSuccess)
  -- the reports say what each statement reaches, after its handlers
  writeSource (mutDir </> "report.sol") (gitEffect ++ unlines
    [ "work : Unit -> String | effect Git ."
    , "work u = (_ = perform Git.note \"x\"; perform Git.status Unit)."
    , "> print (handle " ++ armsWith [("status", "Git.status u -> readNow \"m.txt\""), ("note", "Git.note s -> writePath \"n.txt\" s")] ++ " in { work Unit })."
    , ">! print (writeNow \"n.txt\" \"y\")."
    ])
  let mutSection out = dropWhile (/= "Mutations:") (lines out)
      wanted =
        [ "Mutations:"
        , "  Git.status : observe"
        , "  Git.note : txn"
        , "  Git.add : compensable (unstage)"
        , "  Git.unstage : irreversible"
        , "  Git.push : irreversible"
        , "  statement 1 (`>`):"
        , "    observe: readNow"
        , "    txn: writePath"
        , "  statement 2 (`>!`):"
        , "    irreversible: writeNow"
        ]
  (ecM7, outM7, _) <- sol ["--requirements", mutDir </> "report.sol"]
  expect ("--requirements lists mutations: " ++ outM7) (ecM7 == ExitSuccess && mutSection outM7 == wanted)
  (ecM8, outM8, _) <- sol ["--effects", mutDir </> "report.sol"]
  expect ("--effects lists mutations: " ++ outM8) (ecM8 == ExitSuccess && mutSection outM8 == wanted)
  (ecM9, outM9, _) <- sol ["--plan", mutDir </> "report.sol"]
  expect ("--plan lists mutations: " ++ outM9) (ecM9 == ExitSuccess && mutSection outM9 == wanted)
  -- Transaction hooks must not leak an owner or raise Fail from a live log.
  forM_ ["txncore", "txnretry", "txnjournal", "txndurable", "refinedcodec"] $ \fixture ->
    forM_ ["run", "sol"] $ \backend -> do
      (code, out, err) <- readProcessWithExitCode "./fpr" [backend, "tests/base/" ++ fixture ++ ".fpr"] ""
      expect (backend ++ " " ++ fixture ++ ": " ++ out ++ err)
        (code == ExitSuccess && (fixture ++ ": HOLDS") `elem` lines out)
  let rejectedTxn file reason src = do
        let path = tmpDir </> file
        writeSource path (unlines (["C = use \"std/txn/core\".", "T = use \"std/txn\"."] ++ src))
        (code, out, err) <- readProcessWithExitCode "./fpr" ["check", path] ""
        expect (file ++ ": " ++ out ++ err) (code /= ExitSuccess && reason `isInfixOf` (out ++ err))
  rejectedTxn "txn-bad.fpr" "pure higher-order"
    [ "bad k log = d = T.choose (T.RolledBack C.Conflict k 0); (Ok d, log).",
      "main = (r, a) = T.run 1 bad T.fixed (fn ms -> Ok Unit) C.empty; C.close a." ]
  rejectedTxn "txn-unhandled.fpr" "cannot require effect"
    [ "bad : Int -> T.Decision | pure .",
      "bad k = T.choose (T.RolledBack C.Conflict k 0).",
      "main = print (bad 0)." ]
  rejectedTxn "txn-policy.fpr" "single-use closure"
    [ "bad : C.Owner -> T.Failure -> T.Decision | pure .",
      "bad owner failure = handle T.Fail.raise f -> (_ = C.close owner; T.Stop) in { T.choose failure }.",
      "body k log = (Err C.Conflict, log).",
      "main = (r, a) = T.run 2 body (bad C.empty) (fn ms -> Ok Unit) C.empty; C.close a." ]
  let badApi = tmpDir </> "impure-api.fpr"
  writeSource badApi (unlines
    [ "profile extbase.",
      "Api = use \"std/api\".",
      "N = Refine (n : Int | n > 0).",
      "bad n view = _ = print n; Some n.",
      "main = r = Api.get \"test\" \"test\" (Api.field \"query\" \"n\" \"integer\" \"positive\" None @N) \"int\" @N bad; print r.path." ])
  (ecApi, outApi, errApi) <- readProcessWithExitCode "./fpr" ["check", badApi] ""
  expect ("read API refuses an impure callback: " ++ outApi ++ errApi)
    (ecApi /= ExitSuccess && "requires a pure callback" `isInfixOf` (outApi ++ errApi))
  (ecSlots, slots, _) <- sol ["--plan", "sol/examples/deferred_publish.sol"]
  expect ("plan counts result statements and visits producers once: " ++ slots)
    (ecSlots == ExitSuccess && "Statement 4 [transactional >]" `isInfixOf` slots
      && length (filter (isInfixOf "Perform: Release.uploadLater") (lines slots)) == 2)
  -- the library's effects declare their classes: a file write through
  -- Ops.FileWrite is transactional, so a handler may not make it immediate
  cwdM <- getCurrentDirectory
  writeSource (mutDir </> "ops.sol") (unlines
    [ "Ops = use \"" ++ (cwdM </> "sol" </> "lib" </> "ops") ++ "\"."
    , ">! print (handle Ops.FileWrite.writeText p s -> (_ = writeNow p s; Ok Unit) | Ops.FileWrite.remove p -> Ok Unit in { 1 })."
    ])
  (ecM10, outM10, errM10) <- sol ["--check", mutDir </> "ops.sol"]
  expect ("Ops.FileWrite is declared txn: " ++ outM10 ++ errM10)
    (ecM10 /= ExitSuccess && "the handler of 'Ops.FileWrite.writeText' reaches writeNow (irreversible)" `isInfixOf` (outM10 ++ errM10))

  -- 48. Mutation classes, stage 2: deferred work
  -- (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, section 14). `Defer.run`
  -- queues work for the moment after the statement commits; the statement
  -- stays a transaction; a later statement reads the value.
  let defDir = tmpDir </> "defer"
      defRun name src args = do
        writeSource (defDir </> name) src
        (code, out, err) <- sol (args ++ [defDir </> name])
        pure (code, out, err)
      pushEffect = "Git = Effect { push : String -> Result Unit String | irreversible, pushLater : String -> Deferred (Result Unit String) | deferred }.\n"
      mark = defDir </> "pushed.txt"
      built = defDir </> "built.txt"
      publishScript = pushEffect ++ unlines
        [ "publish : String -> Deferred (Result Unit String) | effect Git, IO ."
        , "publish remote = (_ = writePath \"" ++ built ++ "\" \"built\"; perform Git.pushLater remote)."
        , "pushed = > handle Git.push r -> Ok Unit"
        , "  | Git.pushLater r -> Defer.run \"git push {r}\" (fn _ -> (_ = appendNow \"" ++ mark ++ "\" \"{r};\"; _ = print \"pushing {r}\"; Ok Unit))"
        , "  in { publish \"origin\" }."
        , "> print \"then {Defer.value pushed}\"."
        ]
  createDirectoryIfMissing True defDir
  -- the irreversible work sits in a `>` statement, runs after its commit,
  -- and a later statement reads the settled value
  (ecD1, outD1, errD1) <- defRun "publish.sol" publishScript []
  markD1 <- readFile mark
  expect ("deferred work runs after the commit and its value is read later: " ++ outD1 ++ errD1)
    (ecD1 == ExitSuccess && lines outD1 == ["pushing origin", "then Ok ()"] && markD1 == "origin;")
  -- a statement re-run on a conflict runs its deferred work once
  writeFile mark ""
  envD <- getEnvironment
  -- (only the first statement: the second prints, which guarded retry does not repeat)
  writeSource (defDir </> "retry.sol") (unlines (takeWhile (not . isPrefixOf "> print") (lines publishScript)))
  (ecD2, outD2, errD2) <- readCreateProcessWithExitCode ((proc "./fpr" ["sol", defDir </> "retry.sol"]) {env = Just (("SOL_FORCE_RETRY", "1") : envD)}) ""
  markD2 <- readFile mark
  expect ("a re-run statement runs its deferred work once: " ++ outD2 ++ errD2 ++ markD2)
    (ecD2 == ExitSuccess && markD2 == "origin;" && length (filter (== "pushing origin") (lines outD2)) == 1 && "retrying" `isInfixOf` errD2)
  -- a statement that aborts runs none of it
  writeFile mark ""
  (ecD3, outD3, errD3) <- defRun "abort.sol"
    ("> (d = Defer.run \"never\" (fn _ -> appendNow \"" ++ mark ++ "\" \"ran\"); error \"stop\").\n") []
  markD3 <- readFile mark
  expect ("an aborted statement runs no deferred work: " ++ outD3 ++ errD3) (ecD3 /= ExitSuccess && markD3 == "")
  -- a deferred value is not read in the statement that made it
  (ecD4, outD4, errD4) <- defRun "early.sol" "> (d = Defer.run \"later\" (fn _ -> 1); print (Defer.value d)).\n" []
  expect ("a deferred value is not read before its statement commits: " ++ outD4 ++ errD4)
    (ecD4 /= ExitSuccess && "\"later\" has not run" `isInfixOf` (outD4 ++ errD4))
  -- deferred work that fails leaves the statement committed and stops the run
  writeFile built ""
  (ecD5, outD5, errD5) <- defRun "fail.sol"
    ("x = > (_ = writePath \"" ++ built ++ "\" \"kept\"; Defer.run \"boom\" (fn _ -> error \"no\")).\n> print \"not reached\".\n") []
  builtD5 <- readFile built
  expect ("failed deferred work leaves the statement committed: " ++ outD5 ++ errD5)
    (ecD5 /= ExitSuccess && builtD5 == "kept" && "deferred work failed after its statement committed (boom)" `isInfixOf` errD5 && not ("not reached" `isInfixOf` outD5))
  -- the checks do not count what deferred work reaches, and count what a
  -- handler does at once
  (ecD6, outD6, errD6) <- defRun "now.sol"
    (pushEffect ++ "> print (handle Git.push r -> Ok Unit | Git.pushLater r -> (_ = appendNow \"" ++ mark ++ "\" r; Defer.done (Ok Unit)) in { 1 }).\n") ["--check"]
  expect ("a deferred operation is not implemented by immediate code: " ++ outD6 ++ errD6)
    (ecD6 /= ExitSuccess && "the handler of 'Git.pushLater' reaches appendNow (irreversible): the operation is declared deferred" `isInfixOf` (outD6 ++ errD6))
  (ecD7, outD7, errD7) <- defRun "rule.sol" "> writeNow \"x\" \"y\".\n" ["--check"]
  expect ("the same write outside Defer.run is still refused: " ++ outD7 ++ errD7) (ecD7 /= ExitSuccess)
  -- Plan.record keeps the operation's type and notes the step
  (ecD8, outD8, errD8) <- defRun "plan.sol"
    (pushEffect ++ "> print (handle Git.push r -> Plan.record \"git push {r}\" (Ok Unit) | Git.pushLater r -> Defer.done (Ok Unit) in { perform Git.push \"origin\" }).\n") []
  expect ("Plan.record answers its stand-in and the run lists the note: " ++ outD8 ++ errD8)
    (ecD8 == ExitSuccess && lines outD8 == ["Ok ()", "[sol] planned, not run:", "  git push origin"])
  -- a dry run commits nothing, runs no deferred work, and says where it stops
  writeFile mark ""
  writeFile built ""
  (ecD9, outD9, errD9) <- defRun "publish.sol" publishScript ["--dry-run"]
  markD9 <- readFile mark
  builtD9 <- readFile built
  expect ("a dry run commits nothing and runs no deferred work: " ++ outD9 ++ errD9)
    (ecD9 == ExitSuccess && markD9 == "" && builtD9 == ""
      && all (`isInfixOf` outD9) ["statement 1 (`>`): would commit 1 effect(s), then run 1 deferred step(s)", "  deferred: git push origin", "stops here: this statement reads the result of deferred work"])
  (ecD10, outD10, errD10) <- defRun "now2.sol" ("> writePath \"" ++ built ++ "\" \"a\".\n>! appendNow \"" ++ mark ++ "\" \"b\".\n> print \"after\".\n") ["--dry-run"]
  markD10 <- readFile mark
  expect ("a dry run stops at the first `>!` statement: " ++ outD10 ++ errD10)
    (ecD10 == ExitSuccess && markD10 == "" && "stops at statement 2 (`>!`)" `isInfixOf` outD10 && not ("after" `isInfixOf` outD10))
  -- the example
  (ecD11, outD11, errD11) <- sol ["sol/examples/deferred_publish.sol"]
  expect ("the deferred example runs: " ++ outD11 ++ errD11)
    (ecD11 == ExitSuccess && lines outD11 == ["built index.json", "uploading index.json", "published", "built notes.txt", "rehearsed", "[sol] planned, not run:", "  upload notes.txt (after the commit)"])

  -- 49. Mutation classes, stage 3: undo and journalled operations
  -- (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, section 15). A
  -- compensable primitive runs at once in a `>` statement and is undone if
  -- the statement does not commit; an irreversible operation in a `>!` stage
  -- is journalled, so `--resume` does not repeat it.
  let undoDir = tmpDir </> "undo"
      uFile n = undoDir </> n
      spec argv = "(ProcessSpec [" ++ intercalate ", " (map show argv) ++ "] \"\" [] \"\" 5000)"
      okDef = "ok r = case r of Ok v -> v | Err e -> error \"failed: {e}\".\n"
      undoBody end = "unsafe program.\n" ++ okDef ++ "> (_ = ok (Fs.copyNew " ++ show (uFile "a.txt") ++ " " ++ show (uFile "b.txt") ++ " 4096);"
        ++ " _ = ok (Fs.renameNew " ++ show (uFile "a.txt") ++ " " ++ show (uFile "c.txt") ++ ");"
        ++ " _ = ok (Proc.runUndoable " ++ spec ["touch", uFile "t.txt"] ++ " " ++ spec ["rm", uFile "t.txt"] ++ ");"
        ++ " _ = writePath " ++ show (uFile "log.txt") ++ " \"x\"; " ++ end ++ ").\n"
      undoRun name src args extraEnv = do
        writeSource (uFile name) src
        envU <- getEnvironment
        readCreateProcessWithExitCode ((proc "./fpr" ("sol" : args ++ [uFile name])) {env = Just (extraEnv ++ envU)}) ""
      present = mapM (doesFileExist . uFile) ["a.txt", "b.txt", "c.txt", "t.txt", "log.txt"]
      resetUndo = do
        ex <- doesDirectoryExist undoDir
        when ex (removeDirectoryRecursive undoDir)
        createDirectoryIfMissing True undoDir
        writeFile (uFile "a.txt") "alpha"
  -- an aborted statement leaves nothing behind
  resetUndo
  (ecU1, outU1, errU1) <- undoRun "abort.sol" (undoBody "error \"stop\"") [] []
  stU1 <- present
  expect ("an aborted `>` statement undoes its compensable operations: " ++ outU1 ++ errU1 ++ show stU1)
    (ecU1 /= ExitSuccess && stU1 == [True, False, False, False, False])
  -- a committed one keeps them
  resetUndo
  (ecU2, outU2, errU2) <- undoRun "commit.sol" (undoBody "Unit") [] []
  stU2 <- present
  expect ("a committed `>` statement keeps them: " ++ outU2 ++ errU2 ++ show stU2)
    (ecU2 == ExitSuccess && stU2 == [False, True, True, True, True])
  -- a conflict undoes them and the statement runs again
  resetUndo
  (ecU3, outU3, errU3) <- undoRun "retry.sol" (undoBody "Unit") [] [("SOL_FORCE_RETRY", "1")]
  stU3 <- present
  logU3 <- readFile (uFile "log.txt")
  expect ("a re-run statement undoes and does them again: " ++ outU3 ++ errU3 ++ show stU3)
    (ecU3 == ExitSuccess && stU3 == [False, True, True, True, True] && logU3 == "x" && "retrying" `isInfixOf` errU3)
  -- a dry run undoes them
  resetUndo
  (ecU4, outU4, errU4) <- undoRun "commit.sol" (undoBody "Unit") ["--dry-run"] []
  stU4 <- present
  expect ("a dry run undoes them: " ++ outU4 ++ errU4 ++ show stU4) (ecU4 == ExitSuccess && stU4 == [True, False, False, False, False])
  -- the new names do not overwrite
  resetUndo
  writeFile (uFile "b.txt") "old"
  (ecU5, outU5, errU5) <- undoRun "exists.sol" ("> print (Fs.copyNew " ++ show (uFile "a.txt") ++ " " ++ show (uFile "b.txt") ++ " 4096).\n") [] []
  bU5 <- readFile (uFile "b.txt")
  expect ("Fs.copyNew refuses a target that exists: " ++ outU5 ++ errU5) (ecU5 == ExitSuccess && "Err" `isInfixOf` outU5 && bU5 == "old")
  -- Http.get is a GET and nothing else
  (ecU6, outU6, errU6) <- undoRun "http.sol" "> print (Http.get (HttpOptions 1000 1000 1000 NoRedirect \"\" []) (HttpRequest \"POST\" \"http://127.0.0.1:1/\" [] (Bytes.empty Unit))).\n" [] []
  expect ("Http.get refuses another method: " ++ outU6 ++ errU6) (ecU6 == ExitSuccess && "Err" `isInfixOf` outU6 && "GET" `isInfixOf` outU6)
  -- what has no inverse is still refused in `>`
  forM_ [("writeNow \"x\" \"y\"", "writeNow"), ("Fs.copyNow \"a\" \"b\" 1", "Fs.copyNow"), ("NativeGit.commitNow 1000 \".\" \"a\" \"b\" \"c\"", "NativeGit.commitNow")] $ \(call, name) -> do
    (ecU7, outU7, errU7) <- undoRun "refused.sol" ("> " ++ call ++ ".\n") ["--check"] []
    expect (name ++ " is still refused in a `>` statement: " ++ outU7 ++ errU7) (ecU7 /= ExitSuccess && name `isInfixOf` (outU7 ++ errU7))
  -- an inverse that is only asserted needs `unsafe`
  let undoable = "Proc.runUndoable " ++ spec ["true"] ++ " " ++ spec ["true"]
  (ecU9, outU9, errU9) <- undoRun "asserted.sol" ("> " ++ undoable ++ ".\n") ["--check"] []
  expect ("Proc.runUndoable is refused outside unsafe code: " ++ outU9 ++ errU9)
    (ecU9 /= ExitSuccess && "uses Proc.runUndoable, whose inverse is asserted and not checked" `isInfixOf` (outU9 ++ errU9))
  (ecU10, outU10, errU10) <- undoRun "asserted_fn.sol" ("go : unsafe Unit -> Result ProcessResult String | effect IO .\ngo u = " ++ undoable ++ ".\n> go Unit.\n") ["--check"] []
  expect ("a function marked unsafe may use it: " ++ outU10 ++ errU10) (ecU10 == ExitSuccess)
  -- the report names the class
  (ecU8, outU8, errU8) <- undoRun "report.sol" ("> Fs.renameNew \"a\" \"b\".\n") ["--effects"] []
  expect ("the report lists a compensable primitive: " ++ outU8 ++ errU8) (ecU8 == ExitSuccess && "compensable: Fs.renameNew" `isInfixOf` (outU8 ++ errU8))

  -- journalled operations: the stage fails after two steps; resumed, the
  -- steps that finished are not repeated and the one that failed is
  let stState = undoDir </> "state"
      stLog = uFile "steps.txt"
      step tag = "Proc.runNow " ++ spec ["/bin/sh", "-c", "echo " ++ tag ++ " >> " ++ stLog]
      gate = "Proc.runNow " ++ spec ["/bin/sh", "-c", "echo gate >> " ++ stLog ++ "; test -f " ++ uFile "go"]
      stageSrc = okDef ++ unlines
        [ "passed r = case r of Ok v -> v | Err e -> error \"gate\"."
        , ">! stage \"release\" {"
        , "   a = ok (" ++ step "one" ++ ");"
        , "   b = Stage.once \"pair\" (fn u -> (x = ok (" ++ step "two" ++ "); ok (" ++ step "three" ++ ")));"
        , "   c = ok (" ++ gate ++ ");"
        , "   d = if exists " ++ show (uFile "go") ++ " then 0 else error \"no go file\";"
        , "   ok (" ++ step "four" ++ ")"
        , "  }."
        , "> print \"released\"."
        ]
      stEnv = [("SOL_STATE_DIR", stState)]
  resetUndo
  (ecJ1, outJ1, errJ1) <- undoRun "stage.sol" stageSrc [] stEnv
  logJ1 <- readFile stLog
  expect ("the stage fails part way: " ++ outJ1 ++ errJ1) (ecJ1 /= ExitSuccess && lines logJ1 == ["one", "two", "three", "gate"])
  writeFile (uFile "go") ""
  (ecJ2, outJ2, errJ2) <- undoRun "stage.sol" stageSrc ["--resume"] stEnv
  logJ2 <- readFile stLog
  expect ("--resume does not repeat what finished, and tries again what failed: " ++ outJ2 ++ errJ2 ++ logJ2)
    (ecJ2 == ExitSuccess && lines logJ2 == ["one", "two", "three", "gate", "gate", "four"] && "released" `isInfixOf` outJ2
      && "not repeated: Stage.once \"pair\"" `isInfixOf` errJ2 && "runs again, because it failed" `isInfixOf` errJ2)
  -- an operation that started and did not finish stops the resume until
  -- the user says to do it again
  resetUndo
  let slowSrc = unlines
        [ ">! stage \"push\" {"
        , "   a = Proc.runNow " ++ spec ["/bin/sh", "-c", "echo first >> " ++ stLog] ++ ";"
        , "   b = Proc.runNow " ++ spec ["/bin/sh", "-c", "echo second >> " ++ stLog ++ "; test -f " ++ uFile "fast" ++ " || kill -9 $PPID"] ++ ";"
        , "   print \"pushed\""
        , "  }."
        ]
  (ecJ3, outJ3, errJ3) <- undoRun "slow.sol" slowSrc [] stEnv
  expect ("the run is killed inside an operation: " ++ outJ3 ++ errJ3) (ecJ3 /= ExitSuccess)
  writeFile (uFile "fast") ""
  (ecJ4, outJ4, errJ4) <- undoRun "slow.sol" slowSrc ["--resume"] stEnv
  let redoKey = takeWhile (/= '\'') (drop 1 (dropWhile (/= '\'') (snd (breakOn "--redo " (outJ4 ++ errJ4)))))
      breakOn pat str = case [i | i <- [0 .. length str], pat `isPrefixOf` drop i str] of
        i : _ -> splitAt i str
        [] -> (str, "")
  expect ("--resume stops at an operation that may or may not have happened: " ++ outJ4 ++ errJ4)
    (ecJ4 /= ExitSuccess && "started in the earlier run and did not finish" `isInfixOf` (outJ4 ++ errJ4) && "Proc.runNow#" `isPrefixOf` redoKey)
  (ecJ5, outJ5, errJ5) <- undoRun "slow.sol" slowSrc ["--resume", "--redo", redoKey] stEnv
  logJ5 <- readFile stLog
  expect ("--redo runs it again and the first is still not repeated: " ++ outJ5 ++ errJ5 ++ logJ5)
    (ecJ5 == ExitSuccess && lines logJ5 == ["first", "second", "second"] && "pushed" `isInfixOf` outJ5)

  -- regression: --dry-run does not clobber an existing stage journal
  resetUndo
  let dryResSrc = unlines
        [ "> stage \"one\" { _ = writePath " ++ show (uFile "d1.txt") ++ " \"ok\"; Unit }."
        , "> stage \"two\" { if exists " ++ show (uFile "d2go") ++ " then writePath " ++ show (uFile "d2.txt") ++ " \"ok\" else error \"wait\" }."
        ]
  (ecJ6a, _, _) <- undoRun "dryres.sol" dryResSrc [] stEnv
  expect "stage 2 fails before dry-run" (ecJ6a /= ExitSuccess)
  writeFile (uFile "d2go") ""
  (ecJ6b, outJ6b, errJ6b) <- undoRun "dryres.sol" dryResSrc ["--dry-run"] stEnv
  expect ("--dry-run succeeds without touching journal: " ++ outJ6b ++ errJ6b) (ecJ6b == ExitSuccess)
  (ecJ6c, outJ6c, errJ6c) <- undoRun "dryres.sol" dryResSrc ["--resume"] stEnv
  expect ("--resume still skips stage 1 after an intervening --dry-run: " ++ outJ6c ++ errJ6c)
    (ecJ6c == ExitSuccess && "skipping completed stage \"one\"" `isInfixOf` errJ6c)

  -- regression: Proc.streamNow non-zero exit is treated as failed and retried on --resume
  resetUndo
  let streamSrc = unlines
        [ ">! stage \"stream\" {"
        , "   r = Proc.streamNow " ++ spec ["/bin/sh", "-c", "echo s >> " ++ stLog ++ "; test -f " ++ uFile "sgo"] ++ ";"
        , "   case r of Ok 0 -> print \"stream-ok\" | _ -> error \"stream-fail\""
        , "  }."
        ]
  (ecJ7a, _, _) <- undoRun "stream.sol" streamSrc [] stEnv
  expect "stream stage fails on first run" (ecJ7a /= ExitSuccess)
  writeFile (uFile "sgo") ""
  (ecJ7b, outJ7b, errJ7b) <- undoRun "stream.sol" streamSrc ["--resume"] stEnv
  logJ7 <- readFile stLog
  expect ("--resume retries failed Proc.streamNow: " ++ outJ7b ++ errJ7b ++ logJ7)
    (ecJ7b == ExitSuccess && lines logJ7 == ["s", "s"] && "stream-ok" `isInfixOf` outJ7b && "runs again, because it failed" `isInfixOf` errJ7b)

  -- regression: --redo before --dry-run is accepted in any flag order
  (ecJ8, outJ8, errJ8) <- undoRun "flagorder.sol" "> print \"ok\".\n" ["--redo", "foo", "--dry-run"] stEnv
  expect ("--redo KEY --dry-run flag ordering accepted: " ++ outJ8 ++ errJ8) (ecJ8 == ExitSuccess)

  -- regression: Proc.runUndoable in a function guard is still refused without unsafe
  (ecJ9, outJ9, errJ9) <- undoRun "guard_undoable.sol" ("g x | Ok _ <- " ++ undoable ++ " = x.\n> g 1.\n") ["--check"] []
  expect ("Proc.runUndoable in a guard is refused outside unsafe code: " ++ outJ9 ++ errJ9)
    (ecJ9 /= ExitSuccess && "uses Proc.runUndoable, whose inverse is asserted and not checked" `isInfixOf` (outJ9 ++ errJ9))

  -- 50. The walks behind groups 39-43 (a pure callback, a callback's
  --     obligations, raw I/O under a contract, the chain an unmet requirement
  --     names) go into a helper once, not once for every path to it. A
  --     ladder of calls n deep has 2^n paths from its top, and a call is both
  --     a reference and a call site: 4^40 steps for a walk in 50a without
  --     this. terra-ii's training programs spent 25+ minutes in 50a's walk.
  let ladder n =
        ["a0 x = x + 1.", "b0 x = x + 2."]
          ++ concat
            [ [ "a" ++ show k ++ " x = a" ++ show (k - 1) ++ " x + b" ++ show (k - 1) ++ " x.",
                "b" ++ show k ++ " x = a" ++ show (k - 1) ++ " x - b" ++ show (k - 1) ++ " x." ]
              | k <- [1 .. n :: Int] ]
      quickly label src = do
        tops <- parseTops (unlines src)
        let ds = effectDiagnostics (checkEffects impureViewPrimitives tops)
        done <- timeout 60000000 (evaluate (length (show (map diagnosticBody ds))))
        case done of
          Nothing -> putStrLn ("FAIL: " ++ label ++ " (still checking after 60 s: a walk follows every path again)") >> exitFailure
          Just _ -> pure ds
      apply2 = ["apply2 : (a -> b | pure) -> a -> b.", "apply2 f x = f x."]
      loud = ["loud x = (print \"io\"; x)."]
      logged = ["Log = Effect { info : String -> Unit }.", "step : Int -> Int | effect Log."]
  r50a <- quickly "a pure callback over a deep ladder" (ladder 40 ++ ["top x = a40 x."] ++ apply2 ++ ["main = print \"{apply2 top 1}\"."])
  expect ("a pure callback over a deep ladder is accepted: " ++ show (map diagnosticBody r50a)) (null r50a)
  r50b <- quickly "an impure callback past a deep ladder" (ladder 40 ++ loud ++ ["top x = a40 x + loud x."] ++ apply2 ++ ["main = print \"{apply2 top 1}\"."])
  expectMsgs "an impure callback past a deep ladder is refused, through the helpers" r50b ["requires a pure callback: it reaches the impure primitive 'print' via 'loud' via 'top'"]
  r50c <- quickly "a callback's obligations over a deep ladder" (ladder 40 ++ ["top x = a40 x.", "main = print \"{List.map top [1, 2]}\"."])
  expect ("a callback over a deep ladder obliges nothing: " ++ show (map diagnosticBody r50c)) (null r50c)
  r50d <- quickly "a contract without IO over a deep ladder" (ladder 40 ++ ["top x = a40 x."] ++ logged ++ ["step x = (perform Log.info \"s\"; top x).", "main = handle Log.info m -> Unit in { print \"{step 1}\" }."])
  expect ("a contract without IO over a deep pure ladder is accepted: " ++ show (map diagnosticBody r50d)) (null r50d)
  r50e <- quickly "raw I/O past a deep ladder" (ladder 40 ++ loud ++ ["top x = a40 x."] ++ logged ++ ["step x = (perform Log.info \"s\"; top x + loud x).", "main = handle Log.info m -> Unit in { print \"{step 1}\" }."])
  expectMsgs "raw I/O past a deep ladder is found under a contract without IO" r50e ["missing effect 'IO': it reaches the impure primitive 'print' via 'loud'"]
  -- the ladder's foot calls back to its top: every path down it is a cycle
  -- with no requirement of its own, and the requirement is met past them
  r50f <- quickly "a requirement chain past a cyclic ladder"
    ( ["Log = Effect { info : String -> Unit }.", "perf x = (perform Log.info \"p\"; x)."]
        ++ drop 2 (ladder 40)
        ++ ["a0 x = top x.", "b0 x = top x.", "top x = a40 x + perf x.", "main = print \"{top 1}\"."] )
  expectMsgs "the chain of an unmet requirement is found past a cyclic ladder" r50f ["in main: missing effect 'Log' (required by 'perf' via 'top')"]

  -- 51. A requirement is inferred through a chain of calls of any depth.
  --     The fixed point used to stop after 1000 rounds, and a requirement
  --     climbed one caller a round: the functions above that were taken to
  --     require nothing. 51a blamed c1002 in place of main, and 51d, which
  --     handles the effect, was refused.
  let logDecl = ["Log = Effect { info : String -> Unit }."]
      confDecl = ["Conf = Coeffect Int."]
      chain n foot = ("c0 x = " ++ foot ++ ".") : ["c" ++ show k ++ " x = c" ++ show (k - 1) ++ " x." | k <- [1 .. n :: Int]]
      performs = "(perform Log.info \"p\"; x)"
  r51a <- quickly "an effect at the foot of a 1100-deep chain" (logDecl ++ chain 1100 performs ++ ["main = print \"{c1100 1}\"."])
  expectMsgs "an effect at the foot of a 1100-deep chain is missing at its top" r51a ["in main: missing effect 'Log' (required by 'c0' via 'c1100')"]
  r51b <- quickly "a coeffect at the foot of a 1100-deep chain" (confDecl ++ chain 1100 "x + get Conf" ++ ["main = print \"{c1100 1}\"."])
  expectMsgs "a coeffect at the foot of a 1100-deep chain is missing at its top" r51b ["in main: missing coeffect 'Conf' (required by 'c0' via 'c1100')"]
  r51c <- quickly "a declared caller of a 1100-deep chain" (logDecl ++ chain 1100 performs ++ ["step : Int -> Int | pure.", "step x = c1100 x.", "main = print \"{step 1}\"."])
  expect ("a declared caller of a 1100-deep chain is refused once: " ++ show (map diagnosticBody r51c)) (length r51c == 1)
  expectMsgs "a declared caller of a 1100-deep chain is refused" r51c ["effect 'Log' (required by 'c0' via 'c1100')"]
  r51d <- quickly "a handled 1100-deep chain" (logDecl ++ chain 1100 performs ++ ["main = handle Log.info m -> Unit in { print \"{c1100 1}\" }."])
  expect ("a handled 1100-deep chain is accepted: " ++ show (map diagnosticBody r51d)) (null r51d)
  -- the chain closed into one cycle: every function in it requires Log
  r51e <- quickly "an effect in a 1100-long cycle" (logDecl ++ chain 1100 "(perform Log.info \"p\"; c1100 x)" ++ ["main = print \"{c550 1}\"."])
  expectMsgs "an effect in a 1100-long cycle is missing at its caller" r51e ["in main: missing effect 'Log' (required by 'c550')"]
  -- in a cycle, what one function handles is still required of the others
  r51f <- quickly "a handler inside a cycle"
    ( logDecl
        ++ [ "ping x = handle Log.info m -> Unit in { pong x }.",
             "pong x = (perform Log.info \"p\"; ping x).",
             "main = print \"{ping 1}\"." ] )
  expect ("a function that handles its cycle's effect requires nothing: " ++ show (map diagnosticBody r51f)) (null r51f)
  r51g <- quickly "the unhandled side of a cycle"
    ( logDecl
        ++ [ "ping x = handle Log.info m -> Unit in { pong x }.",
             "pong x = (perform Log.info \"p\"; ping x).",
             "main = print \"{pong 1}\"." ] )
  expectMsgs "the other function of that cycle still requires it" r51g ["in main: missing effect 'Log'"]

  -- 52. The built-in labels of raw I/O (direct-calls intent, 31 Dec 2026):
  --     inferred for a function without a contract, checked where a
  --     signature lists them, and `IO` still covers them all. A regression
  --     here is a function that starts a process passing as `| effect IO.Fs`,
  --     a contract that lists `IO` no longer compiling, or a primitive added
  --     to Sol with no row in the table (it would count as plain `IO`
  --     without anyone having decided so).
  let solNames = S.unions [SolMain.solImpurePrimitives `S.difference` impureViewPrimitives, SolMain.immediateOperations, SolMain.tokenOperations, M.keysSet solPrimitiveClasses]
      unlabelled = S.toList (solNames `S.difference` M.keysSet solPrimitiveLabels)
      strange = [(n, l) | (n, ls) <- M.toList solPrimitiveLabels, l <- S.toList ls, l `notElem` (ioEffect : ioLabels)]
  expect ("every Sol primitive has a row in the label table; missing: " ++ show unlabelled) (null unlabelled)
  expect ("the label table uses only the built-in labels: " ++ show strange) (null strange)
  let labelEnv = defaultEffectEnv {envLabels = (`M.lookup` solPrimitiveLabels)}
      labelled src = do
        tops <- parseTops (unlines src)
        pure (checkEffectsIn SolMain.solImpurePrimitives labelEnv tops, tops)
      labelsOf res fn = S.toList (M.findWithDefault S.empty fn (effectIOLabels res))
      spec d = "(ProcessSpec [\"true\", " ++ d ++ "] \"\" [] \"\" 5000)"
      runs = ["h2 dir = Proc.runNow " ++ spec "dir" ++ ".", "h1 dir = h2 dir."]
      refusedWith label src needles = do
        (r, _) <- labelled src
        expect (label ++ " (one error): " ++ show (map diagnosticBody (effectDiagnostics r))) (length (effectDiagnostics r) == 1)
        expectMsgs label (effectDiagnostics r) needles
      accepted label src = do
        (r, _) <- labelled src
        expect (label ++ ": " ++ show (map diagnosticBody (effectDiagnostics r))) (null (effectDiagnostics r))
  -- 52a. inference, with no contract and no feature in the script
  (r52a, t52a) <- labelled
    [ "build dir = Proc.runNow " ++ spec "dir" ++ ".", "mark dir = writePath \"{dir}/ok\" \"done\".", "home u = Env.get \"HOME\".",
      "quiet x = x + 1.", "both dir = (_ = mark dir; build dir).", "main = print \"{quiet 1}\"." ]
  expect ("a script with direct calls is still accepted: " ++ show (map diagnosticBody (effectDiagnostics r52a))) (null (effectDiagnostics r52a))
  expect ("labels are inferred from direct calls: " ++ show (effectIOLabels r52a))
    (labelsOf r52a "build" == ["IO.Proc"] && labelsOf r52a "mark" == ["IO.Fs"] && labelsOf r52a "home" == ["IO.Env"]
       && labelsOf r52a "both" == ["IO.Fs", "IO.Proc"] && M.notMember "quiet" (effectIOLabels r52a))
  let report52a = formatEffectsReport "a.sol" r52a t52a
  expect ("the effects report lists them as inferred: " ++ report52a)
    (all (`isInfixOf` report52a) ["- build | effect IO.Proc  (inferred)", "- mark | effect IO.Fs  (inferred)", "- home | effect IO.Env  (inferred)"]
       && not ("- quiet" `isInfixOf` report52a))
  -- 52b. a declared label is checked, through helpers
  refusedWith "a process under '| effect IO.Fs' is refused, with the primitive and the path"
    (runs ++ ["save : String -> Unit | effect IO.Fs.", "save dir = (_ = writePath \"{dir}/ok\" \"x\"; _ = h1 dir; Unit).", "main = save \"d\"."])
    ["in save: missing effect 'IO.Proc': it reaches the impure primitive 'Proc.runNow' via 'h2' via 'h1' (declare '| effect IO.Proc')"]
  accepted "both labels declared are enough"
    (runs ++ ["save : String -> Unit | effect IO.Fs, IO.Proc.", "save dir = (_ = writePath \"{dir}/ok\" \"x\"; _ = h1 dir; Unit).", "main = save \"d\"."])
  refusedWith "a primitive with two labels needs both"
    ["fetch : String -> Unit | effect IO.Net.", "fetch url = (_ = Http.download url \"out\"; Unit).", "main = fetch \"u\"."]
    ["in fetch: missing effect 'IO.Fs': it reaches the impure primitive 'Http.download'"]
  -- 52c. a primitive no label describes needs `IO`
  refusedWith "write with a computed target is not IO.Fs"
    ["raw : String -> Unit | effect IO.Fs.", "raw target = write target \"x\".", "main = raw \"t\"."]
    ["in raw: missing effect 'IO': it reaches the impure primitive 'write', which no label describes (declare '| effect IO')"]
  accepted "write with a computed target under IO" ["raw : String -> Unit | effect IO.", "raw target = write target \"x\".", "main = raw \"t\"."]
  -- 52d. `IO` covers every label, and a label does not cover `IO`
  accepted "a contract that lists IO may call one that lists labels"
    (runs ++ ["go : String -> Unit | effect IO.Proc.", "go dir = (_ = h1 dir; Unit).", "old : String -> Unit | effect IO.", "old dir = go dir.", "main = old \"d\"."])
  refusedWith "a contract that lists a label may not call one that lists IO"
    ["old : String -> Unit | effect IO.", "old dir = print dir.", "go : String -> Unit | effect IO.Console.", "go dir = old dir.", "main = go \"d\"."]
    ["in go: missing effect 'IO': it calls 'old', which declares IO (declare '| effect IO')"]
  refusedWith "a callee's label has to be declared by its caller"
    (runs ++ ["go : String -> Unit | effect IO.Proc.", "go dir = (_ = h1 dir; Unit).", "up : String -> Unit | effect IO.Fs.", "up dir = go dir.", "main = up \"d\"."])
    ["in up: missing effect 'IO.Proc': it calls 'go', which declares IO.Proc (declare '| effect IO.Proc')"]
  -- 52e. contracts written before there were labels mean what they did
  refusedWith "a contract with no IO at all still asks for IO"
    ["Log = Effect { info : String -> Unit }.", "step : String -> Unit | effect Log.", "step dir = (perform Log.info dir; writePath dir \"x\").",
     "main = handle Log.info m -> Unit in { step \"d\" }."]
    ["in step: missing effect 'IO': it reaches the impure primitive 'writePath' (declare '| effect IO')"]
  refusedWith "a callee's label is raw I/O to a contract that declares none"
    (runs ++ ["Log = Effect { info : String -> Unit }.", "go : String -> Unit | effect IO.Proc.", "go dir = (_ = h1 dir; Unit).",
              "step : String -> Unit | effect Log.", "step dir = (perform Log.info dir; go dir).", "main = handle Log.info m -> Unit in { step \"d\" }."])
    ["in step: missing effect 'IO': it calls 'go', which declares IO.Proc (declare '| effect IO')"]
  -- 52f. deferred work is caused by the function that defers it
  (r52f, _) <- labelled ["later d = Defer.run \"l\" (fn u -> Proc.runNow " ++ spec "d" ++ ").", "main = later \"d\"."]
  expect ("Defer.run around a process reports IO.Proc: " ++ show (effectIOLabels r52f)) (labelsOf r52f "later" == ["IO.Proc"])
  accepted "Defer.run under the label of its work"
    ["later : String -> Unit | effect IO.Proc.", "later d = (_ = Defer.run \"l\" (fn u -> Proc.runNow " ++ spec "d" ++ "); Unit).", "main = later \"d\"."]
  -- 52g. a capability token form is reported, and is not raw I/O to a contract
  (r52g, _) <- labelled ["start c s = Proc.runWith c s.", "main = print \"x\"."]
  expect ("a token form is reported under its label: " ++ show (effectIOLabels r52g)) (labelsOf r52g "start" == ["IO.Proc"])
  accepted "a token form needs no label declared"
    ["keep : String -> Unit | effect IO.Fs.", "keep d = (_ = writePath d \"x\"; Unit).", "start : a -> b -> c | effect IO.Fs.", "start c s = (_ = keep \"d\"; Proc.runWith c s).", "main = print \"x\"."]
  -- 52h. a cycle shares what any of its functions reaches
  (r52h, _) <- labelled ["ping n = (_ = timeNow Unit; pong n).", "pong n = (_ = readPath \"f\"; ping n).", "main = ping 1."]
  expect ("both functions of a cycle have both labels: " ++ show (effectIOLabels r52h))
    (labelsOf r52h "ping" == ["IO.Clock", "IO.Fs"] && labelsOf r52h "pong" == ["IO.Clock", "IO.Fs"])
  -- 52i. a pure callback may not be one that declares a label
  refusedWith "a function that declares a label is not a pure callback"
    ["apply2 : (a -> b | pure) -> a -> b.", "apply2 f x = f x.", "stamp : Int -> Int | effect IO.Clock.", "stamp x = (_ = timeNow Unit; x).", "main = print \"{apply2 stamp 1}\"."]
    ["'stamp' declares IO.Clock"]
  -- 52j. where a front end has no table, an impure primitive is plain `IO`
  t52j <- parseTops (unlines ["poke x = (print \"p\"; x).", "say : Int -> Int | effect IO.Console.", "say x = poke x.", "main = print \"{say 1}\"."])
  let r52j = checkEffects impureViewPrimitives t52j
  expect ("with no table an impure primitive is plain IO: " ++ show (effectIOLabels r52j)) (S.toList (M.findWithDefault S.empty "poke" (effectIOLabels r52j)) == [ioEffect])
  expectMsgs "with no table a label is not enough for it" (effectDiagnostics r52j) ["in say: missing effect 'IO': it reaches the impure primitive 'print', which no label describes via 'poke'"]
  -- 52k. a label has no operations
  refusedWith "a label cannot be performed"
    ["go x = perform IO.Proc.run x.", "main = go 1."]
    ["'IO.Proc' is a built-in label of raw I/O and has no operations"]

  putStrLn "EffectsCheck: all 52 test groups passed!"
