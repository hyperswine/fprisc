-- The typed IR's own checks (docs/2026-10-20-TYPED-IR-M1.md): the verifier
-- accepts a well-formed function and refuses each malformation by name;
-- the lowering of hand-written Core in the shapes the generator produces
-- gives a verified function whose dump is stable and whose evaluation
-- answers, traps and orders its effects as the legacy backend does.
-- Run: cabal exec -- runghc -w -icompiler tests/TypedIR.hs
import Codegen.Dump (dumpFn)
import Codegen.Eval
import Codegen.IR
import Codegen.Expression (lowerFn, lowerProgram, Prim (..))
import Codegen.Policy (m2Policy, Policy (..), Profile (..), StackPolicy (..), policyWidth, validatePolicy)
import Codegen.Simplify (simplifyFn, simplifyProgram)
import Codegen.Split (splitEntryValues)
import Codegen.Verify (verifyFn, verifyProgram, verifyProgramWidth, opSignature, simdExprOk)
import Control.Monad (unless, forM_)
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import FPRISC (Core (..))
import qualified Core.LoweringPlan as Plan

check :: String -> Bool -> IO ()
check name yes = unless yes (error ("FAIL: " ++ name))

expectRefusal :: String -> String -> Either String () -> IO ()
expectRefusal name needle r = case r of
  Left msg | needle `isInfixOf` msg -> pure ()
  Left msg -> error ("FAIL: " ++ name ++ ": refused for another reason: " ++ msg)
  Right () -> error ("FAIL: " ++ name ++ ": accepted")

-- fn one (n) -> val: n < 2 ? n : (n - 1)
good :: Fn
good =
  Fn "one" ["n"] TVal (BId 0)
    [ Block (BId 0) [(VId 0, TVal)]
        [ Instr Nothing OStackCheck, Instr Nothing OSafepoint,
          Instr (Just (VId 1, TInt)) (OUntag (VId 0)),
          Instr (Just (VId 2, TInt)) (OConstInt 2),
          Instr (Just (VId 3, TPred)) (OCmp Lt (VId 1) (VId 2)) ]
        (TCondBr (VId 3) (BId 1) [] (BId 2) []),
      Block (BId 1) [] [] (TRet (VId 0)),
      Block (BId 2) []
        [ Instr (Just (VId 4, TInt)) (OConstInt 1),
          Instr (Just (VId 5, TInt)) (OArith Sub (VId 1) (VId 4)),
          Instr (Just (VId 6, TVal)) (OTag (VId 5)) ]
        (TRet (VId 6))
    ]

withBlocks :: ([Block] -> [Block]) -> Fn
withBlocks f = good {fnBlocks = f (fnBlocks good)}

editBlock :: BId -> (Block -> Block) -> Fn
editBlock b f = withBlocks (map (\x -> if bId x == b then f x else x))

-- the generator's Core for fib and for a self loop, as FPR_DUMP_CORE shows them
var :: String -> Core
var = CVar

app :: String -> [Core] -> Core
app f = foldl CApp (CVar f)

fibCore, sumCore, addCore :: ([String], Core)
fibCore = (["a"], CLet "n" (var "a") (CLet "s" (app "<" [var "n", CInt 2])
  (CIf (CTagEq 1 1 (var "s")) (var "n")
     (app "+" [app "fib" [app "-" [var "n", CInt 1]], app "fib" [app "-" [var "n", CInt 2]]]))))
sumCore = (["a", "b"], CLet "n" (var "a") (CLet "acc" (var "b") (CLet "s" (app "==" [var "n", CInt 0])
  (CIf (CTagEq 1 1 (var "s")) (var "acc") (app "sum" [app "-" [var "n", CInt 1], app "+" [var "acc", var "n"]])))))
addCore = (["a", "b"], app "+" [var "a", var "b"])

-- Only exact Int arithmetic admits these rewrites. The evaluator compares
-- the entire outcome, including division traps and the safepoint event trace.
exactIntChecks :: IO ()
exactIntChecks = do
  let val n op = Instr (Just (VId n,TVal)) op
      lit n k = [Instr (Just (VId n,TInt)) (OConstInt k),val (n+1) (OTag (VId n))]
      ar n op a b = val n (OArithVal op (VId a) (VId b))
      tick = Instr Nothing OSafepoint
      test label ins answer expected = do
        let f = Fn "arith" ["x","y"] TVal (BId 0)
                  [Block (BId 0) [(VId 0,TVal),(VId 1,TVal)]
                    (Instr Nothing OStackCheck : lit 2 0 ++ lit 4 1 ++ ins) (TRet (VId answer))]
            run g = evalProgram (M.singleton "arith" g) "arith"
        (g,_) <- either error pure (simplifyFn M.empty f)
        check (label ++ " operations") ([k | b <- fnBlocks g, Instr _ (OArithVal k _ _) <- bInstrs b] == expected)
        forM_ [[RInt x,RInt y] | (x,y) <- [(0,0),(-7,3),(2^(100::Int),-2^(90::Int))]] $ \args ->
          check (label ++ " outcome") (run f args == run g args)
  test "chained identities" [ar 6 Add 3 0,ar 7 Sub 6 3,ar 8 Mul 5 7,ar 9 Mul 8 5] 9 []
  test "zero product" [ar 6 Mul 0 3] 6 []
  test "self difference" [ar 6 Sub 0 0] 6 []
  test "propagate self difference" [ar 6 Sub 0 0,ar 7 Sub 1 6,ar 8 Mul 7 6] 8 []
  test "dead exact chain" [ar 6 Add 0 1,ar 7 Mul 6 1] 0 []
  test "commuted nested share" [ar 6 Add 0 1,ar 7 Add 1 0,ar 8 Mul 6 1,ar 9 Mul 1 7,ar 10 Add 8 9] 10 [Add,Mul,Add]
  test "subtraction order" [ar 6 Sub 0 1,ar 7 Sub 1 0,ar 8 Add 6 7] 8 [Sub,Sub,Add]
  -- A fuel tick can suspend execution but cannot mutate exact Ints. The
  -- outcome comparison above also requires its event to survive, even for
  -- promoted numbers. In contrast, a division still blocks the path proof.
  test "share exact sum across tick" [ar 6 Add 0 1,tick,ar 7 Add 0 1,ar 8 Add 6 7] 8 [Add,Add]
  test "trapping path barrier" [ar 6 Add 0 1,tick,ar 7 Div 0 1,ar 8 Add 0 1,ar 9 Add 6 8] 9 [Add,Div,Add,Add]
  test "strict zero product" [tick,ar 6 Div 0 1,ar 7 Mul 3 6,tick] 7 [Div]
  test "dead division" [ar 6 Div 0 1,ar 7 Add 6 0] 0 [Div]

main :: IO ()
main = do
  exactIntChecks
  -- Column memory is representation-checked and cannot be CSE'd across a
  -- store/call. A load cannot consume an arbitrary tagged value directly.
  let memTypes v = Right (if v == VId 0 then TAddr else TInt)
  check "word load signature" (opSignature memTypes (OLoad TInt (VId 0) 8) == Right (Just TInt))
  check "address load signature" (opSignature memTypes (OLoad TAddr (VId 0) 0) == Right (Just TAddr))
  check "store signature" (opSignature memTypes (OStore TInt (VId 0) 8 (VId 1)) == Right Nothing)
  check "mutable reads ordered" (opEffect (OLoad TInt (VId 0) 0) == Reads)
  check "column stores ordered" (opEffect (OStore TInt (VId 0) 0 (VId 1)) == Writes)
  check "load rejects tagged base" (case opSignature (const (Right TVal)) (OLoad TInt (VId 0) 0) of Left _ -> True; _ -> False)
  check "load rejects float-register representation" (case opSignature memTypes (OLoad TF64 (VId 0) 0) of Left _ -> True; _ -> False)
  check "store rejects mismatched value" (case opSignature memTypes (OStore TAddr (VId 0) 0 (VId 1)) of Left _ -> True; _ -> False)
  let builtin64 = m2Policy {polProfile=Builtin,polFuel=False,polStackCheck=StackStatic}
      builtin32 = builtin64 {polProfile=Builtin32}
      builtinArc = builtin64 {polProfile=BuiltinArc}
  check "builtin policies have explicit word widths" (policyWidth builtin64==W64 && policyWidth builtin32==W32)
  check "builtin policies require fixed stacks and no actor fuel" (validatePolicy builtin64==Right () && validatePolicy builtin32==Right ()
    && validatePolicy builtinArc==Right ()
    && either (const True) (const False) (validatePolicy builtin64 {polFuel=True})
    && either (const True) (const False) (validatePolicy builtin64 {polStackCheck=StackCheckEveryEntry}))
  check "hosted policies cannot omit stack-growth checks" (all (either (const True) (const False) . validatePolicy) [m2Policy {polProfile=p,polStackCheck=StackStatic} | p<-[HostedBase,QosApp,Rv32]])
  case lowerFn builtin64 M.empty M.empty M.empty "bare" (["x"],CVar "x") of
    Right f -> check "builtin lowering adds no hosted stack/fuel obligations" (all (null . bInstrs) (fnBlocks f))
    Left msg -> error msg
  let rv32 = m2Policy {polProfile=Rv32,polFloatInline=False}
      float64 = CApp (CApp (CVar "f64frombits") (CInt 4293918720)) (CInt 7)
      float32 = CApp (CVar "f32frombits") (CInt 4294967295)
  forM_ [("boxed64",float64,W64,18442240474082181127),("boxed32",float32,W32,4294967295)] $ \(name,body,width,bits) ->
    case lowerFn rv32 M.empty M.empty M.empty name ([],body) of
      Left why -> error why
      Right fn -> do
        check "RV32 float payload is not lowered through a tagged Int" (OBoxedFloat width bits `elem` [op | b<-fnBlocks fn, Instr _ op<-bInstrs b])
        check "boxed float representation is width-specific" (verifyProgramWidth W32 (M.singleton name fn)==Right () && either (const True) (const False) (verifyProgramWidth W64 (M.singleton name fn)))
  check "boxed float verifier rejects payload truncation" (all (either (const True) (const False) . opSignature (const (Right TVal))) [OBoxedFloat W32 (-1),OBoxedFloat W32 4294967296,OBoxedFloat W64 18446744073709551616])
  let shadow = M.singleton "f32frombits" (["bits"],CVar "bits")
  case lowerFn rv32 shadow M.empty M.empty "shadow" ([],CApp (CVar "f32frombits") (CInt 37)) of
    Left why -> error why
    Right fn -> check "float literal recognition respects primitive shadowing" (all (\op -> case op of OBoxedFloat {} -> False; _ -> True) [op | b<-fnBlocks fn, Instr _ op<-bInstrs b])
  -- SIMD pair bodies: one checked Int + or -, or an F64 tree, with captures,
  -- an F64 body + - * only, within the 15 scratch registers
  check "SIMD int body of one op" (simdExprOk True (SInt Add SLane (SConst 1)) == Right ())
  check "SIMD int body refuses two ops" (either (const True) (const False) (simdExprOk True (SInt Add (SInt Add SLane (SConst 1)) (SConst 2))))
  check "SIMD int body refuses a multiply" (either (const True) (const False) (simdExprOk True (SInt Mul SLane (SConst 2))))
  check "SIMD float body" (simdExprOk False (SFloat FMul (SFloat FAdd SLane (SConst 3)) SLane) == Right ())
  check "SIMD float body refuses division" (either (const True) (const False) (simdExprOk False (SFloat FDiv SLane (SConst 3))))
  check "SIMD float body refuses an Int op" (either (const True) (const False) (simdExprOk False (SInt Add SLane (SConst 3))))
  check "SIMD register budget" (either (const True) (const False) (simdExprOk False (iterate (\e -> SFloat FAdd e (SConst 1)) SLane !! 16)))
  check "SIMD register budget edge" (simdExprOk False (iterate (\e -> SFloat FAdd e SLane) SLane !! 15) == Right ())
  check "counted safepoint charges" (either (const True) (const False) (opSignature memTypes (OSafepointN 0)))
  -- an Int pair says whether both lanes are small Ints; a float pair says nothing
  check "SIMD pair signature" (opSignature memTypes (OSimdPair True (SInt Add SLane (SConst 1)) [] (VId 0)) == Right (Just TPred))
  check "SIMD float pair signature" (opSignature memTypes (OSimdPair False (SFloat FAdd SLane SLane) [] (VId 0)) == Right Nothing)
  check "small-word test signature" (opSignature (const (Right TInt)) (OSmallWord (VId 0)) == Right (Just TPred))
  check "small-word test takes a raw word" (either (const True) (const False) (opSignature (const (Right TVal)) (OSmallWord (VId 0))))
  let capTypes v = Right (if v == VId 0 then TAddr else TInt)
      capOp = OSimdPair True (SInt Sub (SCapture 0) SLane) [VId 1] (VId 0)
  check "SIMD captured pair signature" (opSignature capTypes capOp == Right (Just TPred))
  check "SIMD captures participate in SSA uses" (opUses capOp == [VId 0,VId 1])
  check "SIMD capture uses are substituted" (opUses (mapOpUses (\(VId v) -> VId (v+2)) capOp) == [VId 2,VId 3])
  check "SIMD capture rejects the wrong raw representation" (either (const True) (const False) (opSignature (const (Right TAddr)) capOp))
  check "SIMD capture rejects an out-of-range index" (either (const True) (const False) (opSignature capTypes (OSimdPair True (SInt Add SLane (SCapture 1)) [VId 1] (VId 0))))
  check "SIMD capture rejects a negative index" (either (const True) (const False) (opSignature capTypes (OSimdPair True (SInt Add SLane (SCapture (-1))) [VId 1] (VId 0))))
  check "RVV lanes signature" (opSignature (\v -> Right (if v == VId 0 then TAddr else TInt)) (ORvvLanes (VId 0) (VId 1)) == Right (Just TPred))
  -- A live computation before the second test must survive dispatch sharing.
  let dispatch prefix = Fn "dispatch" ["x"] TVal (BId 0)
        [Block (BId 0) [(VId 0,TVal)]
          [Instr Nothing OStackCheck, Instr (Just (VId 1,TPred)) (OVariantTest 901 1 (VId 0))]
          (TCondBr (VId 1) (BId 2) [] (BId 1) []),
         Block (BId 1) [] (prefix ++ [Instr (Just (VId 2,TInt)) (OConstInt 17),
           Instr (Just (VId 3,TVal)) (OTag (VId 2)),Instr (Just (VId 4,TPred)) (OVariantTest 901 2 (VId 0))])
          (TCondBr (VId 4) (BId 3) [] (BId 4) []),
         Block (BId 2) [] [] (TRet (VId 0)), Block (BId 3) [] [] (TRet (VId 3)),
         Block (BId 4) [] [] (TRet (VId 0))]
      ops f = [o | b <- fnBlocks f, Instr _ o <- bInstrs b]
      sharedDispatch f = OVariantOf 901 (VId 0) `elem` ops f
  case simplifyFn M.empty (dispatch []) of
    Right (f,_) -> check "dispatch retains the pure prefix" (sharedDispatch f && OConstInt 17 `elem` ops f && verifyFn M.empty f==Right ())
    Left err -> error err
  case simplifyFn M.empty (dispatch [Instr Nothing OSafepoint]) of
    Right (f,_) -> check "dispatch respects fuel" (not (sharedDispatch f) && OSafepoint `elem` ops f)
    Left err -> error err
  -- float trees: a chain of single-use F64 operations fuses; a result used
  -- twice keeps its definition; the scratch-register budget is respected
  let fval = \v -> Right TVal
      chain = Fn "chain" ["a", "b", "c"] TVal (BId 0)
        [ Block (BId 0) [(VId 0, TVal), (VId 1, TVal), (VId 2, TVal)]
            [ Instr Nothing OStackCheck
            , Instr (Just (VId 3, TVal)) (OFloatBin FMul (VId 0) (VId 1))
            , Instr (Just (VId 4, TVal)) (OFloatBin FAdd (VId 3) (VId 2))
            , Instr (Just (VId 5, TVal)) (OFloatBin FSub (VId 4) (VId 0)) ]
            (TRet (VId 5)) ]
      shared = chain {fnBlocks = [ b {bInstrs = bInstrs b ++ [Instr (Just (VId 6, TVal)) (OFloatBin FAdd (VId 3) (VId 3))], bTerm = TRet (VId 6)} | b <- fnBlocks chain ]}
      treesOf f = [t | b <- fnBlocks f, Instr _ (OFloatTree t) <- bInstrs b]
      binsOf f = length [() | b <- fnBlocks f, Instr _ (OFloatBin {}) <- bInstrs b]
  case simplifyFn M.empty chain of
    Right (f, _) -> do
      check "float chain fuses into one tree" (treesOf f == [FNode FSub (FNode FAdd (FNode FMul (FLeaf (VId 0)) (FLeaf (VId 1))) (FLeaf (VId 2))) (FLeaf (VId 0))] && binsOf f == 0)
      check "the fused function verifies" (verifyFn M.empty f == Right ())
    Left e -> error ("FAIL: float chain: " ++ e)
  let interleave extra = chain {fnBlocks = [b {bInstrs = take 2 (bInstrs b) ++ extra ++ drop 2 (bInstrs b)} | b <- fnBlocks chain]}
      load = [Instr (Just (VId 6,TAddr)) (OAddress (VId 0)),Instr (Just (VId 7,TVal)) (OLoad TVal (VId 6) 0)]
      loaded = interleave load
      used = loaded {fnBlocks = [b {bInstrs = [case i of
                Instr d (OFloatBin FAdd a _) -> Instr d (OFloatBin FAdd a (VId 7))
                _ -> i | i <- bInstrs b]} | b <- fnBlocks loaded]}
  case simplifyFn M.empty used of
    Right (f,_) -> check "a read preserves the float tree" (binsOf f == 0 && length (treesOf f)==1 && verifyFn M.empty f==Right ())
    Left err -> error err
  case simplifyFn M.empty (interleave [Instr Nothing OSafepoint]) of
    Right (f,_) -> check "fuel separates float trees" (binsOf f == 1 && any (elem (Instr Nothing OSafepoint) . bInstrs) (fnBlocks f))
    Left err -> error err
  case simplifyFn M.empty shared of
    Right (f, _) -> check "a twice-used float result keeps its definition" (binsOf f >= 1 && all (\t -> ftreeLeaves t /= [VId 0, VId 1]) (treesOf f) || binsOf f == 3)
    Left e -> error ("FAIL: shared float: " ++ e)
  check "float tree signature" (opSignature fval (OFloatTree (FNode FAdd (FLeaf (VId 0)) (FLeaf (VId 1)))) == Right (Just TVal))
  check "float tree budget" (either (const True) (const False) (opSignature fval (OFloatTree (iterate (\t -> FNode FAdd (FLeaf (VId 0)) t) (FLeaf (VId 1)) !! 8))))
  check "float tree registers" (ftreeRegisters (FNode FAdd (FNode FMul (FLeaf (VId 0)) (FLeaf (VId 1))) (FLeaf (VId 2))) == 2)
  let cmpChain = Fn "cmpChain" ["a","b","c"] TPred (BId 0)
        [Block (BId 0) [(VId 0,TVal),(VId 1,TVal),(VId 2,TVal)]
          [Instr (Just (VId 3,TVal)) (OFloatBin FMul (VId 0) (VId 1)),
           Instr (Just (VId 4,TVal)) (OFloatBin FAdd (VId 3) (VId 2)),
           Instr (Just (VId 5,TPred)) (OFloatCmp Lt (VId 4) (VId 0))] (TRet (VId 5))]
      to32 (Instr d (OFloatBin o a b)) = Instr d (OFloat32Bin o a b)
      to32 (Instr d (OFloatCmp o a b)) = Instr d (OFloat32Cmp o a b)
      to32 i = i
      cmp32 = cmpChain {fnBlocks=[b {bInstrs=map to32 (bInstrs b)} | b<-fnBlocks cmpChain]}
  forM_ [(cmpChain,False),(cmp32,True)] $ \(input,single) -> case simplifyFn M.empty input of
    Right (f,_) -> check "comparison absorbs its arithmetic tree at the matching precision"
      (length [() | b<-fnBlocks f,Instr _ op<-bInstrs b, case op of OFloatCmpTree {} -> not single; OFloat32CmpTree {} -> single; _ -> False] == 1
       && sum (map (length . bInstrs) (fnBlocks f)) == 1)
    Left e -> error e
  check "F32 tree signature" (opSignature fval (OFloat32Tree (FNode FMul (FLeaf (VId 0)) (FLeaf (VId 1)))) == Right (Just TVal))
  check "comparison accounts for the live left root in the right tree budget"
    (either (const True) (const False) (opSignature fval (OFloatCmpTree Eq (FLeaf (VId 0)) (iterate (\t -> FNode FAdd (FLeaf (VId 0)) t) (FLeaf (VId 1)) !! 7))))
  -- the verifier
  check "a well-formed function verifies" (verifyFn M.empty good == Right ())
  expectRefusal "missing entry" "entry block missing" (verifyFn M.empty good {fnEntry = BId 9})
  expectRefusal "duplicate block" "duplicate block id" (verifyFn M.empty (withBlocks (\bs -> bs ++ [head bs])))
  expectRefusal "double definition" "defined twice"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bInstrs = bInstrs b ++ [Instr (Just (VId 4, TInt)) (OConstInt 3)]})))
  expectRefusal "use before definition" "used before its definition"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bInstrs = reverse (bInstrs b)})))
  expectRefusal "use without dominance" "does not dominate"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bTerm = TRet (VId 6)})))
  expectRefusal "undefined value" "never defined"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bTerm = TRet (VId 77)})))
  expectRefusal "wrong operand type" "TInt needed"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bInstrs = [Instr (Just (VId 5, TInt)) (OArith Sub (VId 0) (VId 0)), Instr (Just (VId 6, TVal)) (OTag (VId 5))]})))
  expectRefusal "illegal conversion" "TPred needed"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bInstrs = [Instr (Just (VId 6, TVal)) (OBoolOf (VId 0))]})))
  expectRefusal "declared type disagrees" "operation gives"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bInstrs = [Instr (Just (VId 4, TInt)) (OConstInt 1), Instr (Just (VId 5, TInt)) (OArith Sub (VId 1) (VId 4)), Instr (Just (VId 6, TInt)) (OTag (VId 5))]})))
  expectRefusal "discarded result" "result is discarded"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bInstrs = [Instr Nothing (OConstInt 1)]})))
  expectRefusal "branch on a value" "TPred needed"
    (verifyFn M.empty (editBlock (BId 0) (\b -> b {bTerm = TCondBr (VId 0) (BId 1) [] (BId 2) []})))
  expectRefusal "return of an Int" "TVal needed"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bTerm = TRet (VId 5)})))
  expectRefusal "jump to a missing block" "missing block"
    (verifyFn M.empty (editBlock (BId 0) (\b -> b {bTerm = TCondBr (VId 3) (BId 1) [] (BId 8) []})))
  expectRefusal "edge argument count" "passes 1 arguments"
    (verifyFn M.empty (editBlock (BId 0) (\b -> b {bTerm = TCondBr (VId 3) (BId 1) [VId 0] (BId 2) []})))
  expectRefusal "edge argument type" "TInt needed"
    (verifyFn M.empty (withBlocks (\bs -> [if bId x == BId 1 then x {bParams = [(VId 9, TInt)]} else if bId x == BId 0 then x {bTerm = TCondBr (VId 3) (BId 1) [VId 0] (BId 2) []} else x | x <- bs])))
  expectRefusal "unreachable block" "unreachable"
    (verifyFn M.empty (withBlocks (++ [Block (BId 3) [] [] (TRet (VId 0))])))
  expectRefusal "malformed call" "3 arguments for 1 parameters"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bInstrs = [Instr (Just (VId 8, TVal)) (OCall (Callee "one" Local [TVal] TVal) [VId 0, VId 0, VId 0])], bTerm = TRet (VId 8)})))
  expectRefusal "call convention disagrees with the callee" "its entry takes"
    (verifyProgram (M.fromList [("one", good), ("two", (editBlock (BId 1) (\b -> b {bInstrs = [Instr (Just (VId 8, TVal)) (OCall (Callee "one" Local [TVal, TVal] TVal) [VId 0, VId 0])], bTerm = TRet (VId 8)})) {fnName = "two"})]))
  expectRefusal "a shift of a tagged word" "TInt needed"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bInstrs = [Instr (Just (VId 4, TInt)) (OConstInt 1), Instr (Just (VId 5, TInt)) (OShift Shl (VId 0) (VId 4)), Instr (Just (VId 6, TVal)) (OTag (VId 5))]})))
  expectRefusal "a bit operation declared a predicate" "operation gives"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bInstrs = [Instr (Just (VId 4, TInt)) (OConstInt 1), Instr (Just (VId 5, TPred)) (OBit BAnd (VId 1) (VId 4)), Instr (Just (VId 6, TVal)) (OBoolOf (VId 5))]})))
  expectRefusal "arity above the ceiling" "above the ceiling"
    (verifyFn M.empty (let ps = [(VId (100 + i), TVal) | i <- [0 .. 64]] in good {fnBlocks = [Block (BId 0) ps [Instr Nothing OStackCheck, Instr Nothing OSafepoint] (TRet (VId 100))]}))
  expectRefusal "an unreachable terminator without a reason" "without a reason"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bTerm = TUnreachable ""})))
  expectRefusal "an empty symbol" "empty symbol"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bInstrs = [Instr (Just (VId 8, TVal)) (OSymbol "")], bTerm = TRet (VId 8)})))
  expectRefusal "const outside the Int range" "outside the Int range"
    (verifyFn M.empty (editBlock (BId 2) (\b -> b {bInstrs = [Instr (Just (VId 4, TInt)) (OConstInt (2 ^ (62 :: Int))), Instr (Just (VId 5, TInt)) (OArith Sub (VId 1) (VId 4)), Instr (Just (VId 6, TVal)) (OTag (VId 5))]})))
  expectRefusal "a tagged value stored as a field's word" "TInt needed"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bInstrs = [Instr (Just (VId 8, TVal)) (OWordOfInt (VId 0))], bTerm = TRet (VId 8)})))
  expectRefusal "a field's range upside down" "is no range of small Ints"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bInstrs = [Instr (Just (VId 8, TInt)) (OIntOfWord 5 3 (VId 0)), Instr (Just (VId 9, TVal)) (OTag (VId 8))], bTerm = TRet (VId 9)})))
  expectRefusal "a field's range past the small one" "is no range of small Ints"
    (verifyFn M.empty (editBlock (BId 1) (\b -> b {bInstrs = [Instr (Just (VId 8, TInt)) (OIntOfWord 0 (2 ^ (62 :: Int)) (VId 0)), Instr (Just (VId 9, TVal)) (OTag (VId 8))], bTerm = TRet (VId 9)})))
  putStrLn "Typed IR verifier: a well-formed function accepted, 27 malformations refused by name PASS"
  -- the lowering of the generator's shapes
  let prog = M.fromList [("fib", fibCore), ("sum", sumCore), ("addovf", addCore)]
      (lowered, failures) = lowerProgram m2Policy prog prog M.empty M.empty
  check "every fixture function lowers" (null failures && M.size lowered == 3)
  check "the lowered program verifies" (verifyProgram lowered == Right ())
  let dumps = M.map dumpFn lowered
  check "a dump is deterministic" (M.map dumpFn (fst (lowerProgram m2Policy prog prog M.empty M.empty)) == dumps)
  check "fib's self call is a call, its tail is a return" ("call fib" `isInfixOf` (dumps M.! "fib") && "br b0" `notElem` lines (dumps M.! "fib"))
  check "sum's self tail call is the loop through the entry" ("  br b0(" `isInfixOf` (dumps M.! "sum"))
  check "every function enters through its stack check and safepoint" (all (\d -> "  stackcheck\n  safepoint\n" `isInfixOf` d) (M.elems dumps))
  -- the evaluator against the legacy results (tests/typed_ir/scalar.fpr run by check_typed_ir.py)
  let fib20 = evalProgram lowered "fib" [RInt 20]
      sum100 = evalProgram lowered "sum" [RInt 100, RInt 0]
      ovf = evalProgram lowered "addovf" [RInt intMax, RInt 1]
  check "fib 20 = 6765" (ocResult fib20 == Right (RInt 6765))
  -- FPR_TYPED_IR_SPLIT_ENTRY (docs/2026-10-22-TYPED-IR-FIB.md): the entry's
  -- single-predecessor successors get their own copies of the entry values
  let splitProg = M.map splitEntryValues lowered
      splitCases = [("fib", [RInt 0]), ("fib", [RInt 1]), ("fib", [RInt 15]), ("sum", [RInt 100, RInt 0]),
                    ("sum", [RInt 0, RInt 7]), ("addovf", [RInt intMax, RInt 1]), ("addovf", [RInt 3, RInt 4])]
  check "split entry values verify" (verifyProgram splitProg == Right ())
  check "split entry values give fib's calling arm, and only it, its own parameter"
    (case M.lookup "fib" splitProg of
       Just f -> length [b | b <- fnBlocks f, bId b /= fnEntry f, not (null (bParams b))] == 1
       Nothing -> False)
  check "split entry values leave a loop without calls alone (no copies in its turn)"
    (M.lookup "sum" splitProg == M.lookup "sum" lowered)
  check "split entry values change no result, trap or event order"
    (and [evalProgram splitProg f a == evalProgram lowered f a | (f, a) <- splitCases])
  check "split entry values leave a function without a branching entry alone"
    (M.lookup "addovf" splitProg == M.lookup "addovf" lowered)
  check "fib 20 ticks once per activation" (length [() | EvSafepoint _ <- ocEvents fib20] == 21891)
  check "sum 100 0 = 5050" (ocResult sum100 == Right (RInt 5050))
  check "sum's loop ticks on every turn" (length [() | EvSafepoint _ <- ocEvents sum100] == 101)
  check "exact Int + promotes past intMax instead of trapping"
    (ocResult ovf == Right (RInt (intMax + 1)))
  check "the exact Int + runs after the entry safepoint" (case ocEvents ovf of
    [EvCall "addovf" _, EvStackCheck "addovf", EvSafepoint "addovf"] -> True
    _ -> False)
  -- the bitwise primitives and the shifts (increment 1 of
  -- docs/2026-10-21-TYPED-IR-COVERAGE.md): lowered only as declared HAL
  -- names of arity two; the evaluator states bits.c's semantics
  let hal = M.fromList [(n, Prim 2 (Just ("fpr_g_" ++ n ++ "_call2")) (Just ("fpr_g_" ++ n))) | n <- ["band", "bor", "bxor", "BITSHIFTL", "BITSHIFTR"]]
      bitProg = M.fromList [("shl", (["a", "n"], app "BITSHIFTL" [var "a", var "n"])), ("shr", (["a", "n"], app "BITSHIFTR" [var "a", var "n"])),
                            ("andf", (["a", "b"], app "band" [var "a", var "b"])), ("orf", (["a", "b"], app "bor" [var "a", var "b"])), ("xorf", (["a", "b"], app "bxor" [var "a", var "b"]))]
      (bitIr, bitFail) = lowerProgram m2Policy bitProg bitProg M.empty hal
      bitEval f a b = ocResult (evalProgram bitIr f [RInt a, RInt b])
  check "the bit operations and shifts lower and verify" (null bitFail && M.size bitIr == 5 && verifyProgram bitIr == Right ())
  check "the dump names the operations" ("shift BITSHIFTL" `isInfixOf` dumpFn (bitIr M.! "shl") && "bitval bxor" `isInfixOf` dumpFn (bitIr M.! "xorf"))
  check "band/bor/bxor are two's complement on exact Ints (OBitVal)"
    (bitEval "andf" 12 10 == Right (RInt 8) && bitEval "orf" 12 10 == Right (RInt 14) && bitEval "xorf" 12 10 == Right (RInt 6)
       && bitEval "andf" (-1) 77 == Right (RInt 77) && bitEval "xorf" (-1) 5 == Right (RInt (-6)))
  -- a program function of the primitive's name shadows it, as in the legacy generator
  check "a function named band shadows the primitive"
    (case lowerProgram m2Policy (M.singleton "band" (["a", "b"], app "band" [var "a", var "b"])) (M.singleton "band" (["a", "b"], app "band" [var "a", var "b"])) M.empty hal of
       (ir, []) -> "  br b0(" `isInfixOf` dumpFn (ir M.! "band")
       _ -> False)
  let observedShift = M.fromList
        [("observed",(["x"],var "x")),
         ("shiftOnce",(["x"],app "BITSHIFTL" [app "observed" [var "x"],CInt 3]))]
      (shiftIr,shiftFailures) = lowerProgram m2Policy observedShift observedShift M.empty hal
      shifted = evalProgram shiftIr "shiftOnce" [RInt 5]
  check "literal left shift evaluates its operand exactly once"
    (null shiftFailures && ocResult shifted == Right (RInt 40) &&
     length [() | EvCall "observed" _ <- ocEvents shifted] == 1)
  check "a left shift is the exact product by 2^k" (bitEval "shl" 1 3 == Right (RInt 8) && bitEval "shl" 1 62 == Right (RInt (2 ^ (62 :: Int))) && bitEval "shl" 3 63 == Right (RInt (3 * 2 ^ (63 :: Int))) && bitEval "shl" (-1) 1 == Right (RInt (-2)) && bitEval "shl" 1 64 == Right (RInt (2 ^ (64 :: Int))) && bitEval "shl" (2 ^ (70 :: Int)) 2 == Right (RInt (2 ^ (72 :: Int))))
  check "a right shift is the floor of the quotient by 2^k" (bitEval "shr" (-1) 1 == Right (RInt (-1)) && bitEval "shr" (-8) 1 == Right (RInt (-4)) && bitEval "shr" (-7) 1 == Right (RInt (-4)) && bitEval "shr" 1024 3 == Right (RInt 128) && bitEval "shr" 5 63 == Right (RInt 0) && bitEval "shr" 5 64 == Right (RInt 0) && bitEval "shr" (-5) 500 == Right (RInt (-1)) && bitEval "shr" (2 ^ (72 :: Int)) 70 == Right (RInt 4))
  check "a negative count traps with the primitive's text"
    (bitEval "shl" 1 (-1) == Left (Trap "BITSHIFTL: shift must not be negative") && bitEval "shr" 5 (-7) == Left (Trap "BITSHIFTR: shift must not be negative"))
  check "the trap is an ordered event after the entry" (case ocEvents (evalProgram bitIr "shl" [RInt 1, RInt (-1)]) of
    EvCall "shl" _ : EvStackCheck "shl" : EvSafepoint "shl" : rest -> last rest == EvTrap "BITSHIFTL: shift must not be negative"
    _ -> False)
  check "an undeclared band is still the primitive, refused by name"
    (case lowerProgram m2Policy (M.singleton "andf" (["a", "b"], app "band" [var "a", var "b"])) (M.singleton "andf" (["a", "b"], app "band" [var "a", var "b"])) M.empty M.empty of
       (_, [(_, r)]) -> "primitive `band`" `isInfixOf` r
       _ -> False)
  putStrLn "Typed IR bit operations and shifts: lowered as declared HAL names, bits.c semantics, exact trap text and order PASS"
  -- increment 3: dead arms, nullary definitions, function and HAL values
  let deadTail = (["n"], CIf (app "==" [var "n", CInt 0]) (CInt 10) (CIf (app "==" [var "n", CInt 1]) (CInt 11) (CErr "case: no matching pattern")))
      deadValue = (["n"], app "+" [CIf (app "==" [var "n", CInt 0]) (CInt 10) (CLet "u" (CInt 0) (CErr "no shape matched")), CInt 1])
      bothDead = (["n"], app "+" [CIf (app "==" [var "n", CInt 0]) (CErr "a") (CErr "b"), CInt 1])
      caf = ([], app "+" [CInt 40, CInt 2])
      useCaf = (["n"], app "+" [var "n", var "answer"])
      funValue = (["n"], app "TirProbe.call1" [var "useCaf", var "n"])
      halValue = (["n"], app "TirProbe.call1" [var "TirProbe.cb", var "n"])
      primValue = (["n"], app "TirProbe.call1" [var "str", var "n"])
      workerValue = (["n"], app "TirProbe.call1" [var "$worker.fields.w", var "n"])
      ext3 = M.fromList [("Imp.caf", 0), ("Imp.fun", 2)]
      impCaf = (["n"], app "+" [var "n", var "Imp.caf"])
      impFun = (["n"], app "TirProbe.call1" [var "Imp.fun", var "n"])
      prims3 = M.fromList [("TirProbe.call1", Prim 2 (Just "fpr_g_TirProbe_x2ecall1_call2") (Just "fpr_g_TirProbe_x2ecall1")),
                           ("TirProbe.cb", Prim 1 (Just "fpr_g_TirProbe_x2ecb_call1") (Just "fpr_g_TirProbe_x2ecb")),
                           ("str", Prim 1 (Just "fpr_prim_fn_str") (Just "fpr_prim_obj_str"))]
      prog3 = M.fromList [("deadTail", deadTail), ("deadValue", deadValue), ("answer", caf), ("useCaf", useCaf), ("funValue", funValue),
                          ("halValue", halValue), ("primValue", primValue), ("impCaf", impCaf), ("impFun", impFun), ("$worker.fields.w", (["a"], var "a"))]
      (ir3, fail3) = lowerProgram m2Policy prog3 (M.delete "$worker.fields.w" prog3) ext3 prims3
      dump3 n = dumpFn (ir3 M.! n)
  check ("the increment-3 shapes lower and verify: " ++ show fail3 ++ show (verifyProgram ir3)) (null fail3 && M.size ir3 == 9 && verifyProgram ir3 == Right ())
  check "a dead arm in tail position is the unreachable terminator" ("unreachable \"case: no matching pattern\"" `isInfixOf` dump3 "deadTail")
  check "a dead arm in value position closes its block; the live arm needs no join" ("unreachable \"no shape matched\"" `isInfixOf` dump3 "deadValue" && not ("br b" `isInfixOf` dump3 "deadValue"))
  check "the live arms answer" (ocResult (evalProgram ir3 "deadTail" [RInt 1]) == Right (RInt 11) && ocResult (evalProgram ir3 "deadValue" [RInt 0]) == Right (RInt 11))
  check "a reached dead arm traps with its text, after the entry events"
    (ocResult (evalProgram ir3 "deadTail" [RInt 2]) == Left (Trap "case: no matching pattern")
       && ocResult (evalProgram ir3 "deadValue" [RInt 5]) == Left (Trap "no shape matched")
       && case ocEvents (evalProgram ir3 "deadTail" [RInt 2]) of [EvCall _ _, EvStackCheck _, EvSafepoint _, EvTrap "case: no matching pattern"] -> True; _ -> False)
  let deadProg = M.fromList
        [("both", bothDead),
         ("nested", (["n"], CMk 9 0 [CMk 8 0 [CInt 1], CErr "field", CMk 8 0 [CInt 2]])),
         ("condition", (["n"], CIf (CErr "condition") (CInt 1) (CInt 2))),
         ("argument", (["n"], app "callee" [CMk 8 0 [CInt 1], CErr "argument"])),
         ("callee", (["a","b"], var "a")),
         ("sibling", (["n"], CIf (app "==" [var "n",CInt 0])
           (CLet "x" (CErr "bind") (var "x")) (CInt 42)))]
      (deadIR, deadFailures) = lowerProgram m2Policy deadProg deadProg M.empty M.empty
      deadCases = [("both",0,"a"),("both",1,"b"),("nested",0,"field"),
                   ("condition",0,"condition"),("argument",0,"argument"),("sibling",0,"bind")]
  check "terminated values lower without phantom results or dangling blocks"
    (null deadFailures && verifyProgram deadIR == Right ())
  check "nested termination and both dead arms preserve exact traps"
    (all (\(n,x,msg) -> ocResult (evalProgram deadIR n [RInt x]) == Left (Trap msg)) deadCases)
  check "termination in the first arm does not discard its live sibling"
    (ocResult (evalProgram deadIR "sibling" [RInt 1]) == Right (RInt 42))
  check "earlier allocation survives and later allocation/callee are absent"
    (all (\(n,msg) -> case ocEvents (evalProgram deadIR n [RInt 0]) of
      [EvCall _ _, EvStackCheck _, EvSafepoint _, EvAllocate _ 8 0 [RInt 1], EvTrap t] -> t == msg
      _ -> False) [("nested","field"),("argument","argument")])
  check "split entry values preserve terminated-expression effects and traps"
    (let sp = M.map splitEntryValues deadIR
      in verifyProgram sp == Right () && all (\(n,x,_) -> evalProgram sp n [RInt x] == evalProgram deadIR n [RInt x]) deadCases)
  check "simplification preserves terminated-expression effects and traps"
    (case simplifyProgram deadIR of
      Right (simp,_) -> all (\(n,x,_) -> evalProgram simp n [RInt x] == evalProgram deadIR n [RInt x]) deadCases
      _ -> False)
  check "a nullary definition is evaluated by a call" ("call answer ::  -> val()" `isInfixOf` dump3 "useCaf" && ocResult (evalProgram ir3 "useCaf" [RInt 8]) == Right (RInt 50))
  check "an imported nullary is an imported call" ("call Imp.caf@import ::  -> val()" `isInfixOf` dump3 "impCaf")
  check "a function value is its static PAP" ("funvalue useCaf" `isInfixOf` dump3 "funValue" && "funvalue Imp.fun" `isInfixOf` dump3 "impFun")
  check "a HAL value and a core primitive's value are their objects" ("symbol fpr_g_TirProbe_x2ecb" `isInfixOf` dump3 "halValue" && "symbol fpr_prim_obj_str" `isInfixOf` dump3 "primValue")
  check "a private worker has no function value" (case lowerProgram m2Policy (M.insert "wv" workerValue prog3) (M.singleton "wv" workerValue) M.empty prims3 of (_, [(_, r)]) -> "private worker" `isInfixOf` r; _ -> False)
  check "a name with no object is refused by name" (case lowerProgram m2Policy (M.singleton "f" (["n"], var "Mystery")) (M.singleton "f" (["n"], var "Mystery")) M.empty M.empty of (_, [(_, r)]) -> "HAL value `Mystery`" `isInfixOf` r; _ -> False)
  -- lookups see the whole program, lowering covers the emitted part: a
  -- nullary constructor or a callee elided from this unit is still known
  let whole = M.fromList [("Nil", ([], CMk 7 0 [])), ("helper", (["a"], app "+" [var "a", CInt 1])), ("f", (["n"], CIf (app "==" [var "n", CInt 0]) (var "Nil") (app "helper" [var "n"])))]
      (irE, failE) = lowerProgram m2Policy whole (M.singleton "f" (whole M.! "f")) M.empty M.empty
  check "only the emitted function is lowered, with the elided definitions known" (null failE && M.keys irE == ["f"] && "nullary 7 0" `isInfixOf` dumpFn (irE M.! "f") && "call helper ::" `isInfixOf` dumpFn (irE M.! "f"))
  putStrLn "Typed IR dead arms, nullary definitions, function/HAL/primitive values, whole-program lookups: lowered, verified, evaluated with the legacy trap text PASS"
  -- increment 5: the generic application through fpr_applyN: a local head,
  -- a partial application, an over-saturated spine, a computed head
  let addTo = (["a", "b"], app "+" [var "a", var "b"])
      applyLocal = (["f", "x"], app "+" [app "f" [var "x"], app "f" [app "+" [var "x", CInt 1]]])
      partial = (["n"], app "applyLocal" [app "addTo" [var "n"], CInt 5])
      mkAdd = (["a"], app "addTo" [var "a"])
      over = (["n"], app "mkAdd" [var "n", CInt 7])
      appE hd = foldl CApp hd
      computed = (["n"], appE (CIf (app "<" [var "n", CInt 0]) (var "mkAdd") (var "addTo")) [var "n", CInt 1])
      applyInt = (["n"], app "n" [CInt 1])
      applyBool = (["n"], appE (CMk 1 1 []) [var "n"])
      progA = M.fromList [("addTo", addTo), ("applyLocal", applyLocal), ("partial", partial), ("mkAdd", mkAdd), ("over", over), ("computed", computed), ("applyInt", applyInt), ("applyBool", applyBool)]
      (irA, failA) = lowerProgram m2Policy progA progA M.empty M.empty
      evalA f args = ocResult (evalProgram irA f (map RInt args))
  check ("the application shapes lower and verify: " ++ show failA) (null failA && verifyProgram irA == Right ())
  check "a local head applies" ("apply v0(" `isInfixOf` dumpFn (irA M.! "applyLocal") && evalA "applyLocal" [] == evalA "applyLocal" [] )
  check "a partial application is the function value applied" ("funvalue addTo" `isInfixOf` dumpFn (irA M.! "partial") && "apply " `isInfixOf` dumpFn (irA M.! "partial"))
  check "partial: addTo 3 applied to 5 and 6" (evalA "partial" [3] == Right (RInt 17))
  check "over-saturated: mkAdd n 7 calls mkAdd then applies its result" (evalA "over" [5] == Right (RInt 12))
  check "a computed head applies" (evalA "computed" [-2] == Right (RInt (-1)) && evalA "computed" [4] == Right (RInt 5))
  check "applying an Int or a Bool traps with fpr_applyN's text"
    (evalA "applyInt" [3] == Left (Trap "apply: applied an integer") && evalA "applyBool" [3] == Left (Trap "apply: not a function value"))
  check "the application is an event-ordered call" (case ocEvents (evalProgram irA "partial" [RInt 3]) of
    EvCall "partial" _ : EvStackCheck _ : EvSafepoint _ : EvCall "applyLocal" _ : _ -> True
    _ -> False)
  putStrLn "Typed IR generic application: local, partial, over-saturated and computed heads through the runtime's apply, traps by name PASS"
  let halApps = M.fromList
        [("partialHal", (["n"], app "Test.add" [var "n"])),
         ("opaqueHal", (["n"], app "Test.opaque" [var "n", CInt 1]))]
      halEntries = M.fromList
        [("Test.add", Prim 2 (Just "test_add_call2") (Just "test_add")),
         ("Test.opaque", Prim 1 (Just "test_opaque_call1") (Just "test_opaque"))]
      (halIr, halFailures) = lowerProgram m2Policy halApps halApps M.empty halEntries
  check ("HAL application shapes lower and verify: " ++ show halFailures)
    (null halFailures && verifyProgram halIr == Right ())
  check "a partial HAL call applies the runtime object"
    ("symbol test_add" `isInfixOf` dumpFn (halIr M.! "partialHal") &&
     "apply " `isInfixOf` dumpFn (halIr M.! "partialHal"))
  check "an opaque HAL call uses the PAP instead of a guessed direct entry"
    ("symbol test_opaque" `isInfixOf` dumpFn (halIr M.! "opaqueHal") &&
     "apply " `isInfixOf` dumpFn (halIr M.! "opaqueHal") &&
     not ("call Test.opaque" `isInfixOf` dumpFn (halIr M.! "opaqueHal")))
  putStrLn "Typed IR HAL application: partial and opaque-arity calls use verified function-object application PASS"
  -- increment 4: the simplification passes, verified IR to verified IR,
  -- differential against the evaluator on every fixture program above
  let differential name program calls = do
        (simplified, removed) <- either (error . (("FAIL: " ++ name ++ ": ") ++)) pure (simplifyProgram program)
        check (name ++ ": the simplified program verifies") (verifyProgram simplified == Right ())
        mapM_ (\(fn, args) -> do
          let before = evalProgram program fn args
              after = evalProgram simplified fn args
          unless (before == after) (error ("FAIL: " ++ name ++ ": simplification changed " ++ fn ++ " " ++ show args ++ "\n  " ++ show before ++ "\n  " ++ show after))) calls
        pure (simplified, removed)
  (simpl1, _removed1) <- differential "scalar fixtures" lowered [("fib", [RInt 20]), ("fib", [RInt 0]), ("sum", [RInt 100, RInt 0]), ("addovf", [RInt intMax, RInt 1]), ("addovf", [RInt 1, RInt 2])]
  check "sum lowers exact Int ops without untagging" ("arithval" `isInfixOf` dumpFn (simpl1 M.! "sum") && not ("untag v0" `isInfixOf` dumpFn (simpl1 M.! "sum")))
  check "fib lowers exact Int ops without untagging" ("arithval" `isInfixOf` dumpFn (simpl1 M.! "fib") && "cmpval" `isInfixOf` dumpFn (simpl1 M.! "fib"))
  _ <- differential "bit operations" bitIr [("shl", [RInt 1, RInt 3]), ("shl", [RInt 1, RInt 64]), ("shr", [RInt (-8), RInt 1]), ("andf", [RInt 12, RInt 10])]
  _ <- differential "increment-3 shapes" ir3 [("deadTail", [RInt 1]), ("deadTail", [RInt 2]), ("deadValue", [RInt 0]), ("deadValue", [RInt 5]), ("useCaf", [RInt 8])]
  _ <- differential "generic applications" irA [("partial", [RInt 3]), ("over", [RInt 5]), ("computed", [RInt 4]), ("applyInt", [RInt 3])]
  -- the folds and the threading on hand-written shapes: tag/untag pairs
  -- from a worker boundary, a materialised Bool tested by a branch
  let constantBranch n variant overflowPrefix = Fn n ["x"] TVal (BId 0)
        [Block (BId 0) [(VId 0,TVal)]
          ([Instr Nothing OStackCheck,Instr Nothing OSafepoint,
            Instr (Just (VId 1,TVal)) (ONullary 1 variant),
            Instr (Just (VId 2,TPred)) (OTruth (VId 1)),
            Instr (Just (VId 3,TVal)) (OMake 7001 0 [VId 0])]
           ++if overflowPrefix then [Instr (Just (VId 4,TInt)) (OUntag (VId 0)),Instr (Just (VId 5,TInt)) (OConstInt 1),
              Instr (Just (VId 6,TInt)) (OArith Add (VId 4) (VId 5))] else [])
          (TCondBr (VId 2) (BId 1) [] (BId 2) []),
         Block (BId 1) [] [] (TRet (VId 0)),Block (BId 2) [] [] (TUnreachable "selected panic")]
      constants=M.fromList [(n,constantBranch n v prefix) | (n,v,prefix)<-[
        ("knownTrue",1,False),("knownFalse",0,False),("prefixOverflow",1,True)]]
  (constantIR,_)<-differential "constant Bool branches preserve effects and prefix overflow" constants
    [(n,[RInt v]) | n<-M.keys constants,v<-[intMin,-1,0,intMax]]
  forM_ [(n,v) | n<-M.keys constants,v<-[intMin,-1,0,intMax]] $ \(n,v)->do
    let result=evalProgram constantIR n [RInt v]
    check "constant branch oracle reaches real success/failure, not an evaluator gap"
      (case ocResult result of Left (Stuck _)->False;_->True)
    check "prefix allocation remains observable before branch or overflow"
      (any (\e->case e of EvAllocate _ 7001 0 [RInt x]->x==v;_->False) (ocEvents result))
  check "known Bool guards remove only unreachable arms"
    (all ((==2) . length . fnBlocks) (M.elems constantIR)
     && all (not . any (\b->case bTerm b of TCondBr {}->True;_->False) . fnBlocks) (M.elems constantIR))
  let pairFn = Fn "pair" ["n"] TVal (BId 0)
        [ Block (BId 0) [(VId 0, TVal)]
            [ Instr Nothing OStackCheck, Instr Nothing OSafepoint,
              Instr (Just (VId 1, TInt)) (OUntag (VId 0)),
              Instr (Just (VId 2, TVal)) (OTag (VId 1)),
              Instr (Just (VId 3, TInt)) (OUntag (VId 2)),
              Instr (Just (VId 4, TInt)) (OConstInt 1),
              Instr (Just (VId 5, TInt)) (OArith Add (VId 3) (VId 4)),
              Instr (Just (VId 6, TInt)) (OUntag (VId 0)),
              Instr (Just (VId 7, TInt)) (OArith Mul (VId 5) (VId 6)),
              Instr (Just (VId 8, TVal)) (OTag (VId 7)) ]
            (TRet (VId 8)) ]
      -- if (if n < 3 then True else boolof (n < 10)) then 1 else 2, with the join's truth tested
      joinFn = Fn "join" ["n"] TVal (BId 0)
        [ Block (BId 0) [(VId 0, TVal)]
            [ Instr Nothing OStackCheck, Instr Nothing OSafepoint,
              Instr (Just (VId 1, TInt)) (OUntag (VId 0)),
              Instr (Just (VId 2, TInt)) (OConstInt 3),
              Instr (Just (VId 3, TPred)) (OCmp Lt (VId 1) (VId 2)) ]
            (TCondBr (VId 3) (BId 1) [] (BId 2) []),
          Block (BId 1) [] [Instr (Just (VId 4, TVal)) (ONullary 1 1)] (TBr (BId 3) [VId 4]),
          Block (BId 2) []
            [ Instr (Just (VId 5, TInt)) (OConstInt 10),
              Instr (Just (VId 6, TPred)) (OCmp Lt (VId 1) (VId 5)),
              Instr (Just (VId 7, TVal)) (OBoolOf (VId 6)) ]
            (TBr (BId 3) [VId 7]),
          Block (BId 3) [(VId 8, TVal)] [Instr (Just (VId 9, TPred)) (OTruth (VId 8))] (TCondBr (VId 9) (BId 4) [] (BId 5) []),
          Block (BId 4) [] [Instr (Just (VId 10, TInt)) (OConstInt 1), Instr (Just (VId 11, TVal)) (OTag (VId 10))] (TRet (VId 11)),
          Block (BId 5) [] [Instr (Just (VId 12, TInt)) (OConstInt 2), Instr (Just (VId 13, TVal)) (OTag (VId 12))] (TRet (VId 13)) ]
      hand = M.fromList [("pair", pairFn), ("join", joinFn)]
  check "the hand-written shapes verify" (verifyProgram hand == Right ())
  (simplH, removedH) <- differential "hand-written shapes" hand [("pair", [RInt 5]), ("pair", [RInt intMax]), ("join", [RInt 1]), ("join", [RInt 5]), ("join", [RInt 50])]
  let pairD = dumpFn (simplH M.! "pair")
      joinD = dumpFn (simplH M.! "join")
  check "tag/untag pairs fold and the untags are shared" (M.lookup "pair" removedH == Just 3 && length (filter ("untag" `isInfixOf`) (lines pairD)) == 1 && not ("tag v1" `isInfixOf` pairD))
  check "the materialised Bool is gone: the join block is threaded away" (M.lookup "join" removedH == Just 3 && not ("truth" `isInfixOf` joinD) && not ("boolof" `isInfixOf` joinD) && not ("b3(" `isInfixOf` joinD))
  -- Composed assembly seed 2. The two selections agree even when x*x
  -- promotes. Each false edge still owes its own constructor entry tick.
  let repeated name second extra rhs = Fn name ["x","y"] TVal (BId 0)
        [Block (BId 0) [(VId 0,TVal),(VId 1,TVal)]
           [Instr Nothing OStackCheck,Instr Nothing OSafepoint,
            Instr (Just (VId 2,TPred)) (OEqVal True (VId 0) (VId 1))]
           (TCondBr (VId 2) (BId 1) [VId 0] (BId 2) []),
         Block (BId 2) [] [Instr Nothing OSafepoint] (TBr (BId 1) [VId 1]),
         Block (BId 1) [(VId 3,TVal)]
           ([Instr (Just (VId 4,TVal)) (OArithVal Mul (VId 3) (VId 0))] ++ extra ++
            [Instr (Just (VId 5,TPred)) (OEqVal second (VId 0) (VId 1))])
           (TCondBr (VId 5) (BId 3) [VId 0] (BId 4) []),
         Block (BId 4) [] [Instr Nothing OSafepoint] (TBr (BId 3) [rhs]),
         Block (BId 3) [(VId 6,TVal)]
           [Instr (Just (VId 7,TVal)) (OArithVal Mul (VId 6) (VId 0)),
            Instr (Just (VId 8,TVal)) (OArithVal Sub (VId 4) (VId 7))] (TRet (VId 8))]
      examples = M.fromList [(fnName f,f) | f <-
        [repeated "same" True [] (VId 1), repeated "inverted" False [] (VId 1),
         repeated "different" True [] (VId 0),
         repeated "divide" True [Instr (Just (VId 9,TVal)) (OArithVal Div (VId 0) (VId 1))] (VId 1)]]
      samples = [(1,1),(3,4),(3,0),(intMax,intMax),(intMin,intMax)]
  (folded,_) <- differential "repeated tests" examples
    [(n,[RInt x,RInt y]) | n <- M.keys examples, (x,y) <- samples]
  let ops n = [op | b <- fnBlocks (folded M.! n), Instr _ op <- bInstrs b]
  check "one comparison, no redundant exact arithmetic"
    (length [() | OEqVal{} <- ops "same"] == 1 && null [() | OArithVal{} <- ops "same"])
  forM_ samples $ \(x,y) -> do
    let result = evalProgram folded "same" [RInt x,RInt y]
    check "constant result preserves path-dependent fuel"
      (ocResult result == Right (RInt 0) &&
       length [() | EvSafepoint _ <- ocEvents result] == (if x == y then 1 else 3))
  check "division by zero still traps" (case ocResult (evalProgram folded "divide" [RInt 3,RInt 0]) of
    Left (Trap _) -> True; _ -> False)
  let x = var "x"; y = var "y"
      square = app "*" [x,x]
      select fallback = CIf (app "<" [x,y]) square (CIf (app "==" [x,y]) y fallback)
      diff rhs = app "-" [select x,select rhs]
      common = CLet "a" square (CIf (app "<" [x,y]) (app "+" [square,var "a"]) (var "a"))
      trap = CIf (app "<" [app "/" [x,y],x]) (CLet "a" x (var "a")) (CLet "b" x (var "b"))
      fixtures = M.fromList [(name,(["x","y"],body)) | (name,body) <-
        [("multi",diff x),("oneDifferent",diff y),("across",common),("trap",trap)]]
      (paths,failures) = lowerProgram m2Policy fixtures fixtures M.empty M.empty
      a = Plan.KFact "a"; b = Plan.KFact "b"
      local k r = Plan.PLet k (Plan.PInt 1) (Plan.PRef r)
  check "alpha equivalence respects shadowing"
    (Plan.samePlan (local a a) (local b b) && not (Plan.samePlan (local a a) (local b a)))
  check ("path fixtures lower " ++ show failures) (null failures && verifyProgram paths == Right ())
  (shared,_) <- differential "path agreement" paths
    [(n,[RInt i,RInt j]) | n <- M.keys fixtures, (i,j) <- samples ++ [(8,3),(intMax,0)]]
  let arithmetic n = [op | block <- fnBlocks (shared M.! n), Instr _ (OArithVal op _ _) <- bInstrs block]
  check "exact expressions shared across two decisions" (null (arithmetic "multi"))
  check "a dominating product is reused in a child" (length (filter (== Mul) (arithmetic "across")) == 1)
  check "different path still matters" (ocResult (evalProgram shared "oneDifferent" [RInt 8,RInt 3]) == Right (RInt 5))
  check "identical arms remove the branch but evaluate its condition"
    (null [() | block <- fnBlocks (shared M.! "trap"), TCondBr{} <- [bTerm block]] &&
      case ocResult (evalProgram shared "trap" [RInt 2,RInt 0]) of Left (Trap _) -> True; _ -> False)
  -- the constant edge's block, left empty by the threading, is forwarded:
  -- the first test goes straight to the arm
  check ("the constant edge jumps to its arm, the boolof edge branches on its predicate\n" ++ joinD) ("condbr v3 -> b4() | b2()" `isInfixOf` joinD && "condbr v6 -> b4() | b5()" `isInfixOf` joinD)
  -- a pass whose result does not verify is a compiler error, not a fallback
  let broken = (simplifyFn M.empty pairFn {fnBlocks = [b {bTerm = TRet (VId 99)} | b <- fnBlocks pairFn]})
  check "an unverifiable result is an error naming the pass" (case broken of Left e -> "simplify fold-conversions on pair" `isInfixOf` e; _ -> False)
  -- a Bool branched on twice (QOS's header): the first join may not be
  -- threaded away while the second test still reads its parameter
  let twiceCore = (["a"], CLet "b" (CIf (app "<" [var "a", CInt 0]) (CMk 1 1 []) (CMk 1 0 []))
                    (CLet "x" (CIf (var "b") (CInt 1) (CInt 2))
                      (CLet "y" (CIf (var "b") (CInt 10) (CInt 20)) (app "+" [var "x", var "y"]))))
      twiceProg = M.singleton "twice" twiceCore
      (twiceIr, twiceFail) = lowerProgram m2Policy twiceProg twiceProg M.empty M.empty
  check "the twice-tested Bool lowers" (null twiceFail && M.member "twice" twiceIr)
  case simplifyProgram twiceIr of
    Left err -> error ("FAIL: simplifying a twice-tested Bool: " ++ err)
    Right (twiceSimp, _) -> do
      check "a twice-tested Bool simplifies to a verified function" (verifyProgram twiceSimp == Right ())
      check "and evaluates as before" (and [evalProgram twiceSimp "twice" [RInt a] == evalProgram twiceIr "twice" [RInt a] | a <- [-1, 0, 1]])
      check "to the source's answers" (map (\a -> ocResult (evalProgram twiceSimp "twice" [RInt a])) [-1, 0, 1] == map (Right . RInt) [11, 22, 22])
  putStrLn "Typed IR simplification: conversion pairs folded, Bool joins threaded, pure operations shared per block, dead pure definitions dropped; evaluator results, traps and events unchanged on every fixture PASS"
  -- refusals name the form
  let refused what = case lowerFn m2Policy (M.insert "f" what prog) M.empty M.empty "f" what of
        Left r -> r
        Right _ -> "accepted"
  check "a string literal lowers" (refused ([], CStr "x") == "accepted")
  check "a primitive outside the subset is refused by name" ("primitive `print`" `isInfixOf` refused (["x"], app "print" [var "x"]))
  check "a partial application lowers (the generic application)" (refused (["x"], app "sum" [var "x"]) == "accepted")
  check "a constructor with fields lowers" (refused (["x"], CMk 2 1 [var "x"]) == "accepted")
  let aggregates = M.fromList
        [("make", (["x"], CMk 2 1 [CStr "\NUL\255\256", var "x"])),
         ("field", (["x"], CProj 1 (var "x"))),
         ("len", (["s"], app "String.len" [var "s"])),
         ("at", (["s", "i"], app "String.at" [var "s", var "i"]))]
      stringHal = M.fromList [("String.len", Prim 1 (Just "fpr_g_strlen_call1") Nothing),
                             ("String.at", Prim 2 (Just "fpr_g_charAt_call2") Nothing)]
      (aggIR, aggFailures) = lowerProgram m2Policy aggregates aggregates M.empty stringHal
      bytes = RString [0,255,196,128]
      made = RObj 2 1 [bytes, RInt 17]
  check "aggregates lower and verify" (null aggFailures && verifyProgram aggIR == Right ())
  check "constructor layout and literal bytes" (ocResult (evalProgram aggIR "make" [RInt 17]) == Right made)
  check "projection reads the typed field" (ocResult (evalProgram aggIR "field" [made]) == Right (RInt 17))
  check "length counts bytes including NUL" (ocResult (evalProgram aggIR "len" [bytes]) == Right (RInt 4))
  check "String.at is an unsigned byte" (ocResult (evalProgram aggIR "at" [bytes, RInt 1]) == Right (RInt 255))
  check "String.at reports the exact runtime range trap" (ocResult (evalProgram aggIR "at" [bytes, RInt (-1)]) == Left (Trap "precondition violated: String.at requires (i >= 0 and i < 4), got i=-1"))
  check "String.len reports the exact runtime type trap" (ocResult (evalProgram aggIR "len" [RInt 3]) == Left (Trap "String.len: not a string"))
  _ <- differential "aggregate and string effects" aggIR
    [("make", [RInt 17]), ("field", [made]), ("len", [bytes]),
     ("at", [bytes, RInt 1]), ("at", [bytes, RInt 4]), ("len", [RInt 3])]
  -- arities 9..64 lower (the hart spill cells); a 65th parameter has no convention
  let p32 = m2Policy {polProfile = Rv32}
      (ir32, failures32) = lowerProgram p32 prog prog M.empty M.empty
      hi32 = 1073741823
  check "RV32 lowering verifies under explicit width" (null failures32 && verifyProgramWidth W32 ir32 == Right ())
  check "RV32 exact Int promotes past the 31-bit boundary" (ocResult (evalProgramWidth W32 ir32 "addovf" [RInt hi32, RInt 1]) == Right (RInt (hi32 + 1)))
  let (bitIr32, bitFail32) = lowerProgram p32 bitProg bitProg M.empty hal
  check "RV32 shifts are exact past the 31-bit range"
    (null bitFail32
      && ocResult (evalProgramWidth W32 bitIr32 "shr" [RInt (-1), RInt 31]) == Right (RInt (-1))
      && ocResult (evalProgramWidth W32 bitIr32 "shl" [RInt 1, RInt 30]) == Right (RInt 1073741824)
      && ocResult (evalProgramWidth W32 bitIr32 "shl" [RInt 1, RInt 32]) == Right (RInt 4294967296))
  check "RV32 builds a literal past the 31-bit range exactly" (case lowerFn p32 M.empty M.empty M.empty "wideLiteral" ([], CInt 1073741824) of
    Right f -> ocResult (evalProgramWidth W32 (M.singleton "wideLiteral" f) "wideLiteral" []) == Right (RInt 1073741824)
    _ -> False)
  check "nine parameters lower" (refused (map (: []) "abcdefghi", var "i") == "accepted")
  check "sixty-four parameters lower" (refused (["p" ++ show i | i <- [1 .. 64 :: Int]], var "p64") == "accepted")
  check "a sixty-fifth parameter is refused by name" ("arity above 64" `isInfixOf` refused (["p" ++ show i | i <- [1 .. 65 :: Int]], var "p65"))
  check "a sixty-five-argument spine is no direct call: the generic application" (refused (["x"], app "sum" (replicate 65 (var "x"))) == "accepted"
    && case lowerFn m2Policy prog M.empty M.empty "f" (["x"], app "sum" (replicate 65 (var "x"))) of Right f -> "apply " `isInfixOf` dumpFn f && not ("call sum" `isInfixOf` dumpFn f); _ -> False)
  -- Mixed Int and Bool parameters keep their order through ordinary lowering.
  let mixed z a = ([z,a], CIf (app "<" [var z,CInt 1])
        (CIf (CTagEq 1 1 (var a)) (app "+" [var z,CInt 1]) (app "+" [var z,CInt 2]))
        (app "mixed" [app "-" [var z,CInt 1],var a]))
      boolEq = (["n","b"], CIf (app "==" [var "n",CInt 0])
        (CLet "alias" (var "b") (app "==" [var "alias",CMk 1 1 []]))
        (app "boolEq" [app "-" [var "n",CInt 1],var "b"]))
  forM_ [mixed "z" "a", mixed "a" "z"] $ \def -> do
    let defs = M.fromList [("mixed",def),("boolEq",boolEq)]
        (ir,declined) = lowerProgram m2Policy defs defs M.empty M.empty
    check "mixed parameters lower and verify" (null declined && verifyProgram ir == Right ())
    forM_ [False,True] $ \b -> do
      check "mixed argument order" (ocResult (evalProgram ir "mixed" [RInt 2,rvBool b]) == Right (RInt (if b then 1 else 2)))
      check "Bool equality through a recursive call" (ocResult (evalProgram ir "boolEq" [RInt 3,rvBool b]) == Right (rvBool b))
  -- C1 Piece 1: type-directed case variant tests on statically-typed nominal ADTs
  let listCase = (["xs"], CIf (CTagEq 2 0 (var "xs")) (CInt 0) (CProj 0 (var "xs")))
      recCase = (["r"], CIf (CTagEq 0x00020000 2 (var "r")) (CProj 0 (var "r")) (CProj 1 (var "r")))
      tupCase = (["p"], CIf (CTagEq 4 0 (var "p")) (CProj 0 (var "p")) (CErr "shape"))
      caseProg = M.fromList [("listCase", listCase), ("recCase", recCase), ("tupCase", tupCase)]
      (caseOn, caseFailOn) = lowerProgram m2Policy caseProg caseProg M.empty M.empty
      (caseOff, caseFailOff) = lowerProgram (m2Policy {polTypedCase = False}) caseProg caseProg M.empty M.empty
  check "type-directed case shapes lower and verify"
    (null caseFailOn && null caseFailOff && verifyProgram caseOn == Right () && verifyProgram caseOff == Right ())
  check "nominal ADT case lowers to OVariantTest when polTypedCase is on"
    ("vartest 2 0 " `isInfixOf` dumpFn (caseOn M.! "listCase") && not ("tagtest " `isInfixOf` dumpFn (caseOn M.! "listCase")))
  check "nominal ADT case lowers to OTagTest when polTypedCase is off"
    ("tagtest 2 0 " `isInfixOf` dumpFn (caseOff M.! "listCase") && not ("vartest " `isInfixOf` dumpFn (caseOff M.! "listCase")))
  check "record shape and single-constructor tuple tests keep OTagTest"
    ("tagtest 131072 2 " `isInfixOf` dumpFn (caseOn M.! "recCase") && "tagtest 4 0 " `isInfixOf` dumpFn (caseOn M.! "tupCase"))
  check "OVariantTest and OTagTest agree on nominal ADT values"
    (and [evalProgram caseOn "listCase" [x] == evalProgram caseOff "listCase" [x]
         | x <- [RObj 2 0 [], RObj 2 1 [RInt 42, RObj 2 0 []]]])
  -- a received value is typed by its use: a tuple or an Int is no List
  check "OVariantTest rejects an Int and another type's object like OTagTest"
    (and [evalProgram caseOn "listCase" [x] == evalProgram caseOff "listCase" [x]
         | x <- [RInt 7, RObj 4 0 [RInt 1, RInt 2]]])
  let boolCases=M.fromList [(name,(["value"],CTagEq 1 variant (var "value")))
                           | (name,variant)<-[("isTrue",1),("isFalse",0)]]
      (boolIR,boolFailures)=lowerProgram m2Policy boolCases boolCases M.empty M.empty
  check "Boolean nominal tests lower and verify"
    (null boolFailures && verifyProgram boolIR==Right ())
  forM_ [("isTrue",1),("isFalse",0)] $ \(name,variant)->
    forM_ [RInt 7,RInt 0,RObj 2 0 [],RObj 2 1 [],rvBool True,rvBool False] $ \value->
      check "Boolean patterns reject immediates and other nominal types"
        (ocResult (evalProgram boolIR name [value])==Right (rvBool (value==RObj 1 variant [])))
  -- Pair return alias lowering & dumpFn formatting, plus B2 TRMC OSetField lowering & evaluation
  let pairWorkerDef = (["n"], CMk 4 0 [var "n", app "+" [var "n", CInt 10]])
      pairCallerDef = (["n"], CLet "p" (app "$worker.ret2.mkp" [var "n"])
        (CLet "alias" (var "p")
          (app "+" [CProj 0 (var "alias"), CProj 1 (var "alias")])))
      pairProg = M.fromList [("$worker.ret2.mkp", pairWorkerDef), ("caller", pairCallerDef)]
      (pairIr, pairFail) = lowerProgram m2Policy pairProg pairProg M.empty M.empty
  check "pair worker and aliased pair caller lower and verify"
    (null pairFail && verifyProgram pairIr == Right ())
  check "dumpFn formats private product result"
    ("-> product2 " `isInfixOf` dumpFn (pairIr M.! "$worker.ret2.mkp"))
  check "aliased pair projection evaluates both registers"
    (ocResult (evalProgram pairIr "caller" [RInt 16]) == Right (RInt 42))
  forM_ [2..8] $ \n -> do
    let name = "$worker.ret" ++ show n ++ ".wide"
        fields = [app "+" [var "n", CInt (toInteger i)] | i <- [0..n-1]]
        worker = (["n"], CMk 4 0 fields)
        caller = (["n"], CLet "p" (app name [var "n"])
          (CLet "alias" (var "p") (foldl1 (\a b -> app "+" [a,b]) [CProj i (var "alias") | i <- [0..n-1]])))
        program = M.fromList [(name,worker),("reader",caller)]
        (ir, failures) = lowerProgram m2Policy program program M.empty M.empty
        expected = toInteger (n * 16 + n * (n-1) `div` 2)
        broken edit = M.adjust (\f -> f {fnBlocks=map (\b -> b {bInstrs=edit (bInstrs b)}) (fnBlocks f)}) "reader" ir
        missing = filter (\(Instr _ op) -> op /= OResult (n-1))
        interrupted xs = concatMap (\i@(Instr _ op) -> if op == OResult 1 then [Instr Nothing OSafepoint,i] else [i]) xs
        duplicate = map (\i@(Instr d op) -> if op == OResult 1 then Instr d (OResult 0) else i)
    check "wide product lowering and aliases verify" (null failures && verifyProgram ir == Right ())
    check "wide result evaluator agrees with the independent sum" (ocResult (evalProgram ir "reader" [RInt 16]) == Right (RInt expected))
    forM_ [missing, interrupted, duplicate] $ \edit ->
      check "malformed product packets are refused" (case verifyProgram (broken edit) of Left _ -> True; _ -> False)
  let productZero = "$worker.ret3.zero"
      productJoin = M.fromList
        [(productZero,([],app "$product.pack3" [CInt 4,CInt 5,CInt 6])),
         ("joinReader",(["flag"],CLet "p" (app "$product.value3"
            [CIf (CTagEq 1 1 (var "flag")) (app "$product.pack3" [CInt 1,CInt 2,CInt 3]) (var productZero)])
            (app "+" [CProj 0 (var "p"),CProj 2 (var "p")])))]
      (joinedIr,joinFailures) = lowerProgram m2Policy productJoin productJoin M.empty M.empty
  check "explicit product joins and nullary producers lower without allocation"
    (null joinFailures && verifyProgram joinedIr==Right ())
  forM_ [(RObj 1 1 [],4),(RObj 1 0 [],10)] $ \(flag,want) -> do
    let answer=evalProgram joinedIr "joinReader" [flag]
    check "product join retains every field and its branch" (ocResult answer==Right (RInt want))
    check "product join allocates no constructor" (null [() | EvAllocate {} <- ocEvents answer])
  let nestedProduct = M.singleton "nestedReader" (["flag"],CLet "p"
        (CLet "x" (CInt 9) (CIf (CTagEq 1 1 (var "flag"))
          (app "$product.pack2" [var "x",CInt 3]) (CErr "product dead arm"))) (CProj 0 (var "p")))
      (nestedIr,nestedFailures)=lowerProgram m2Policy nestedProduct nestedProduct M.empty M.empty
  check "inlined product lets and trapping joins retain their packet type"
    (null nestedFailures && verifyProgram nestedIr==Right ()
      && ocResult (evalProgram nestedIr "nestedReader" [RObj 1 1 []])==Right (RInt 9))
  let trmcWorkerDef = (["xs", "root", "last"],
        CIf (CTagEq 2 0 (var "xs")) (var "root")
          (CLet "hd" (app "+" [CProj 0 (var "xs"), CInt 1])
            (CLet "tl" (CProj 1 (var "xs"))
              (CLet "cell" (CMk 2 1 [var "hd", CMk 2 0 []])
                (CLet "u" (app "$trmc.setTail" [var "last", var "cell"])
                  (app "$worker.trmc.mapInc" [var "tl", var "root", var "cell"]))))))
      trmcEntryDef = (["xs"],
        CIf (CTagEq 2 0 (var "xs")) (CMk 2 0 [])
          (CLet "cell0" (CMk 2 1 [app "+" [CProj 0 (var "xs"), CInt 1], CMk 2 0 []])
            (app "$worker.trmc.mapInc" [CProj 1 (var "xs"), var "cell0", var "cell0"])))
      trmcProg = M.fromList [("$worker.trmc.mapInc", trmcWorkerDef), ("mapInc", trmcEntryDef)]
      (trmcIr, trmcFail) = lowerProgram m2Policy trmcProg trmcProg M.empty M.empty
      inList = RObj 2 1 [RInt 5, RObj 2 1 [RInt 5, RObj 2 1 [RInt 10, RObj 2 0 []]]]
      outList = RObj 2 1 [RInt 6, RObj 2 1 [RInt 6, RObj 2 1 [RInt 11, RObj 2 0 []]]]
  check "TRMC worker with $trmc.setTail lowers and verifies"
    (null trmcFail && verifyProgram trmcIr == Right ()
     && "setfield 1 " `isInfixOf` dumpFn (trmcIr M.! "$worker.trmc.mapInc"))
  check "TRMC worker evaluates in-place tail linking with 1 allocation per element"
    (let out = evalProgram trmcIr "mapInc" [inList]
      in ocResult out == Right outList
         && length [() | EvAllocate _ 2 1 _ <- ocEvents out] == 3)
  putStrLn "Typed IR worker metadata: ordered mixed parameters, renaming, Bool equality/aliases, missing and malformed signatures PASS"
  putStrLn "Typed IR lowering: the generator's fib and sum shapes lower, verify, dump stably and evaluate to reference answers, exact traps and structural tick counts; unsupported forms are refused by name PASS"
