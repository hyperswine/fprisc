module Main (main) where

import Compiler.Compile.Support (impureViewPrimitives)
import Control.Monad (unless)
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Diagnostic.Syntax (Diagnostic (..), DiagnosticCode (EffectError), diagnosticBody)
import Effects (EffectContract (..), EffectResult (..), checkEffects)
import Frontend.Parser (program)
import Frontend.Syntax (STop (..))
import Modules (LoadResult (..), hashAST, loadProgram)
import qualified Sol.Lang as SolLang
import System.Directory (createDirectoryIfMissing, removeDirectoryRecursive)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath ((</>))
import System.Process (readProcessWithExitCode)
import Text.Megaparsec (errorBundlePretty, parse)

parseTops :: String -> IO [STop]
parseTops src = case parse program "<test>" src of
  Left e -> putStrLn ("PARSE FAIL:\n" ++ errorBundlePretty e) >> exitFailure
  Right ts -> pure ts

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
main = do
  -- 1. Parsing coeffect, effect, and trailing signature clauses
  t1 <-
    parseTops $
      unlines
        [ "coeffect BuildConfig : Int.",
          "coeffect MainDB : String.",
          "effect Process { run : String -> Int, query : String -> String }.",
          "effect Marker {}.",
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
        == Just (EffectContract (S.fromList ["BuildConfig", "MainDB"]) (S.fromList ["Process", "Marker"]) False True)
    )
  expect
    "optimise contract parsed"
    ( M.lookup "optimise" (effectContractsMap r1)
        == Just (EffectContract S.empty S.empty True True)
    )

  -- 2. Combining effect/coeffect/pure with preconditions and resource bounds
  t2 <-
    parseTops $
      unlines
        [ "coeffect Cfg : Int.",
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
        [ "coeffect Cfg : Int.",
          "coeffect Cfg : String.",
          "effect Proc { run : Int -> Int, run : String -> Int }.",
          "effect Proc { stop : Int -> Int }.",
          "effect Cfg { ping : Int -> Int }."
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
        [ "coeffect Cfg : Int.",
          "effect Proc { run : Int -> Int }.",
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
    [ "unknown coeffect 'MissingCfg'",
      "unknown effect 'MissingEff'",
      "'Proc' is an effect, not a coeffect",
      "'Cfg' is a coeffect, not an effect",
      "cannot declare both '| pure' and coeffect/effect clauses"
    ]

  -- 6. Transitive checking & anti-laundering through unchecked helpers
  t6 <-
    parseTops $
      unlines
        [ "coeffect Cfg : Int.",
          "effect Proc { run : Int -> Int }.",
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
        [ "coeffect Cfg : Int.",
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
  let tmpDir = "/tmp/fprisc-effects-check-test"
  createDirectoryIfMissing True tmpDir
  writeFile
    (tmpDir </> "ModA.fpr")
    ( unlines
        [ "coeffect Config : Int.",
          "effect Log { write : String -> Unit }.",
          "work : Int -> Int | coeffect Config | effect Log.",
          "work x = x + 1."
        ]
    )
  writeFile
    (tmpDir </> "ModB.fpr")
    ( unlines
        [ "coeffect Config : String."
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
      expectMsgs "module-qualified coeffect identity" dMod ["in runWrongMod:", "missing coeffect 'Config@"]

  -- 9. Sol module renaming/qualification preserves coeffect/effect identities
  solModTops <- parseTops "coeffect Cfg : Int.\neffect Log { write : Int -> Int }.\nf : Int -> Int | coeffect Cfg | effect Log.\nf x = x.\n"
  let rn = M.fromList [(n, "m." ++ n) | n <- SolLang.topNames solModTops]
      renamed = SolLang.renameTops rn solModTops
  expect "Sol renameTops preserves valid qualified contracts" (null (effectDiagnostics (checkEffects impureViewPrimitives renamed)))

  -- 10. End-to-end check with ./fpr check (native) and ./fpr sol (Sol)
  writeFile
    (tmpDir </> "native_ok.fpr")
    ( unlines
        [ "coeffect Cfg : Int.",
          "add1 : Int -> Int | pure.",
          "add1 x = x + 1.",
          "main = add1 41."
        ]
    )
  (ec1, out1, err1) <- readProcessWithExitCode "./fpr" ["check", tmpDir </> "native_ok.fpr"] ""
  expect ("native ./fpr check passes valid pure program: " ++ out1 ++ err1) (ec1 == ExitSuccess)

  writeFile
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

  writeFile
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

  writeFile
    (tmpDir </> "sol_ok.sol")
    ( unlines
        [ "coeffect Cfg : Int.",
          "effect Process { run : String -> Int }.",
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
        [ "coeffect Cfg : Int.",
          "readCfg : Int -> Int | coeffect Cfg.",
          "readCfg x = x + get Cfg.",
          "badGet x = get Cfg + x.",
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
      "in badUnknown: unknown coeffect 'NoSuch'"
    ]
  expect "goodPure locally satisfies Cfg via with" (not (any ("goodPure" `isInfixOf`) (map diagnosticBody d11)))

  -- 12. Milestone 2 end-to-end Sol runtime: immutable `with`/`get`, distinct same-type
  --     coeffects, nested shadowing, and unused-coeffect type checking
  writeFile
    (tmpDir </> "sol_coeffects.sol")
    ( unlines
        [ "coeffect ScaleA : Int.",
          "coeffect ScaleB : Int.",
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

  writeFile
    (tmpDir </> "sol_wrong_ty.sol")
    ( unlines
        [ "coeffect ScaleA : Int.",
          "> with \"oops\" as ScaleA in { 1 }."
        ]
    )
  (ec12b, out12b, err12b) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_wrong_ty.sol"] ""
  expect ("sol rejects wrong coeffect type even when unused: " ++ out12b ++ err12b) (ec12b /= ExitSuccess)

  -- 13. Milestone 2 managed providers: acquire -> body -> release, failed acquire skips
  --     body, nested failed inner acquire still releases outer resource
  writeFile
    (tmpDir </> "sol_managed.sol")
    ( unlines
        [ "coeffect ResA : Int.",
          "coeffect ResB : Int.",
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
  writeFile
    (tmpDir </> "native_coeffects.fpr")
    ( unlines
        [ "coeffect ScaleA : Int.",
          "coeffect ScaleB : Int.",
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

  writeFile
    (tmpDir </> "sol_req_fail.sol")
    ( unlines
        [ "coeffect SecretCfg : String.",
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
        [ "effect Math { add : Int -> Int -> Int, neg : Int -> Int }.",
          "badPerform x = perform Math.add x 1.",
          "badOp : Int -> Int | effect Math.",
          "badOp x = perform Math.mul x 2.",
          "badArity : Int -> Int | effect Math.",
          "badArity x = perform Math.add x.",
          "badPartial x = handle Math.add a b -> a + b in { perform Math.add x 1 }.",
          "badExit x = exit x.",
          "badForwardOutside x = forward Math.neg x.",
          "badForwardNoOuter x = handle Math.add a b -> a + b | Math.neg a -> forward Math.neg a in { perform Math.neg x }.",
          "goodPureHandled : Int -> Int | pure.",
          "goodPureHandled x = handle Math.add a b -> a + b | Math.neg a -> 0 - a in { perform Math.add (perform Math.neg x) 10 }."
        ]
  let d16 = effectDiagnostics (checkEffects impureViewPrimitives t16)
  expectMsgs
    "Milestone 3 static checking"
    d16
    [ "in badPerform: effect 'Math' is not in scope",
      "in badOp: effect 'Math' has no operation 'mul'",
      "in badArity: operation 'Math.add' expects 2 argument(s), got 1",
      "in badPartial: handler for effect 'Math' is missing operation(s): neg",
      "in badExit: 'exit' can only be used inside a 'handle' clause",
      "in badForwardOutside: 'forward' can only be used inside a 'handle' clause",
      "in badForwardNoOuter: cannot forward 'Math.neg'"
    ]
  expect "goodPureHandled locally discharges Math inside | pure" (not (any ("goodPureHandled" `isInfixOf`) (map diagnosticBody d16)))

  -- 17. Milestone 3 Sol runtime: perform, pattern-matching handle, single-shot resumption
  writeFile
    (tmpDir </> "sol_effects_basic.sol")
    ( unlines
        [ "Decision = Type (Use Int | Skip).",
          "effect Resolve { ask : Int -> Decision }.",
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
  writeFile
    (tmpDir </> "sol_effects_forward.sol")
    ( unlines
        [ "effect Ask { getVal : Int -> Int }.",
          "askTwice : Int -> Int | effect Ask.",
          "askTwice x = perform Ask.getVal x + perform Ask.getVal (x + 10).",
          "> r = handle Ask.getVal n -> n * 100 in { handle Ask.getVal n -> if n < 5 then n + 1 else forward Ask.getVal n in { askTwice 2 } }; print r."
        ]
    )
  (ec18, out18, err18) <- readProcessWithExitCode "./fpr" ["sol", tmpDir </> "sol_effects_forward.sol"] ""
  expect ("sol forward runtime passes: " ++ out18 ++ err18) (ec18 == ExitSuccess)
  expect ("sol forward output == 1203, got: " ++ show out18) ("1203" `isInfixOf` out18)

  -- 19. Milestone 3 Sol runtime: scoped exit, skipping continuation, managed cleanup on exit, nested exiting handlers
  writeFile
    (tmpDir </> "sol_effects_exit.sol")
    ( unlines
        [ "coeffect Res : Int.",
          "effect Warn { report : Int -> Unit }.",
          "effect Abort { fail : String -> Unit }.",
          "Outcome = Type (Done Int | Stopped Int).",
          "mkProv label val =",
          "  { acquire = fn _ -> (print \"acq:{label}\"; Ok val),",
          "    release = fn v -> (print \"rel:{label}:{v}\"; Ok Unit) }.",
          "work : Int -> Int | coeffect Res | effect Warn.",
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
  writeFile
    (tmpDir </> "native_effects.fpr")
    ( unlines
        [ "effect Ask { getVal : Int -> Int }.",
          "effect Warn { report : Int -> Unit }.",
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

  removeDirectoryRecursive tmpDir
  putStrLn "EffectsCheck: all 20 test groups passed!"
