-- Whole-unit refusals must not expose partial native code. Complete units
-- retain every requested native kernel on each selector.
import Codegen
import qualified Codegen.Kernel as K
import qualified Codegen.Kernel.Plan as Plan
import Codegen.Summary (summarize,summaryFn)
import Codegen.Kernel.Row (mapCalls)
import qualified Codegen.IR as I
import Compiler.DataLayout (Kind(..))
import Codegen.IR (Width(..), ArithOp(..))
import Codegen.Policy (m2Policy, Policy(..), Profile(..))
import Codegen.Target.RV (RVHart(..))
import Codegen.Target.A64 (ObjectFormat(..), HartAccess(..))
import Codegen.Target.Common (noTune, publicSymbols)
import KernelFixtures (callbacksFor)
import qualified Core.Opt.Vector as Vector
import qualified Core.Opt.Vector.Plan as VPlan
import Core.Opt.ProductParameters (emptyProductParameters, withCheckedKinds)
import FPRISC (Core(..))
import qualified Core.LoweringPlan as P
import KernelKinds (verifyProjected,usesPrimitive)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.List (isInfixOf)
import qualified Control.Monad.State.Lazy as Cache
import Control.Monad (forM_, unless)

main :: IO ()
main = do
  let val=I.TVal
      vid=I.VId
      value n=Just (vid n,val)
      entry=I.BId 0
      tick=I.Instr Nothing I.OSafepoint
      block code term=I.Block entry [(vid 0,val),(vid 1,val)] code term
      fun name code term=I.Fn name ["a","b"] val entry [block code term]
      callee name=I.Callee name I.Local [val,val] val
      sub=I.Instr (value 2) (I.OArithVal Sub (vid 0) (vid 1))
      child=fun "child" [tick,sub] (I.TRet (vid 2))
      parent=fun "parent" [tick] (I.TTailCall (callee "child") [vid 1,vid 0])
      simd fn=let inputs=M.fromList [("parent",summarize fn),("child",summarize child)]
              in K.simdCallback True 7 KI (M.map summaryFn (K.kernelCallbackSummaries inputs)) "parent" 1
      noExpr=fun "parent" [tick,sub] (I.TRet (vid 0))
      extra=fun "parent" [tick,sub,I.Instr (value 3) (I.OArithVal Add (vid 0) (vid 1))] (I.TRet (vid 3))
  unless (simd parent == Just (K.SInt Sub K.SLane (K.SCapture 0),1) &&
          simd noExpr==Nothing && simd extra==Nothing &&
          simd (fun "parent" [tick] (I.TTailCall (callee "parent") [vid 0,vid 1]))==Nothing) $
    error "SIMD extraction must preserve callback arguments, fuel, and strict arithmetic"
  let ref = P.PRef . P.KFact
      plus a b = P.PApp "+" [a,b]
      sumBody = plus (plus (ref "acc") (ref "x")) (ref "y")
      pair = pairWith S.empty
      pairWith callees body = Vector.isGpuPairSum (VPlan.SpecPlan (VPlan.ScalarOp VPlan.Fold) "sum" False S.empty
        (Just ([0,1],["acc","x","y"],VPlan.Projected body callees,(1,0))) Nothing Nothing 0 Nothing)
      withUnused rhs = P.PLet (P.KFact "unused") rhs sumBody
      division = P.PApp "/" [P.PInt 1,P.PInt 0]
      floatTest = P.PTag 1 1 (P.PApp "F32.<" [ref "x",ref "x"])
  unless (pair sumBody && pair (withUnused (ref "x")) &&
          not (pair (withUnused (plus (ref "acc") (ref "x")))) &&
          not (pair (plus (ref "acc") (plus (ref "x") (ref "y")))) &&
          not (pairWith (S.singleton "+") sumBody) && not (pair (withUnused division)) && not (pair (plus (ref "acc") (plus (ref "x") (ref "x"))))) $
    error "GPU sum must preserve strict callback work and use each input exactly once"
  unless (usesPrimitive ["F32.<"] floatTest && verifyProjected M.empty ["x"] ([KS],KB) floatTest &&
          not (verifyProjected M.empty ["x"] ([KI],KB) floatTest)) $
    error "projected tag tests retain the arithmetic kind of their operand"

  let key = P.KFact "x"
      intMatch = P.PEqInt (P.PRef key) 0
      templates = M.fromList [("match",(["v"],CInt 99)),("==",(["a","b"],CErr "source equality"))]
      owners body = Vector.checkedCallbacks templates (M.singleton "match" (Right ([key],body)))
  unless (Vector.arithClosure (owners intMatch) ["match"] == Just (S.singleton "match")
          && verifyProjected (Vector.scalarBodies (owners intMatch)) ["x"] ([KI],KB) intMatch
          && not (verifyProjected M.empty ["x"] ([KB],KB) intMatch)
          && Vector.arithClosure (owners (P.PStr "opaque")) ["match"] == Nothing) $
    error "checked scalar admission must preserve intrinsic pattern tests and refuse unsupported owners"

  let app f = foldl CApp (CVar f)
      program = M.fromList
        [("opaque",([],CVar "hostValue")),
         ("inc",(["c","x"],app "+" [CVar "x",CVar "c"])),
         ("map",(["c","v"],app "Vector.Lin.map" [app "inc" [CVar "c"],CVar "v"]))]
  let updateRow tag = (["r"], CMk tag 0 [app "+" [CProj 0 (CVar "r"), CInt 1]])
      compose f g = (["r"], app f [app g [CVar "r"]])
      callbacks = M.fromList [("left", updateRow 81), ("right", updateRow 82),
        ("twice", compose "left" "left"), ("mismatch", compose "left" "right"),
        ("cycle", compose "cycle" "left"),
        ("swap", (["r"], CMk 83 0 [app "+" [CProj k (CVar "r"),CInt 1] | k <- [1,0]])),
        ("swapTwice", compose "swap" "swap")]
      columns _ _ _ = M.fromList [(0,KI),(1,KI)]
      vecSpec fusion kinds cols prog local site = Cache.evalState (Vector.vectorPlanner fusion kinds cols (callbacksFor prog) local site) M.empty
      mapSite f = P.PApp "Vector.Lin.map" [P.PGlobal f,P.PGlobal "v"]
      mapPlan f = case vecSpec False M.empty columns callbacks (const False) (mapSite f) of
        Just (p,_) -> VPlan.spMv p
        Nothing -> Nothing
  unless (maybe False ((==(81,0)) . VPlan.mvTid) (mapPlan "twice") &&
          all ((==Nothing) . mapPlan) ["mismatch","cycle"]) $
    error "record map composition must preserve the guarded shape and terminate on recursive callbacks"
  unless (fmap (map (snd . fst) . VPlan.mvFields) (mapPlan "swapTwice") ==
          Just [[0],[1]]) $
    error "composing a column swap twice must read the original columns"
  let row = P.KFact "row"
      recordTemplates = M.fromList [("update",updateRow 81),("helper",updateRow 82)]
      checkedRows helper = Vector.checkedCallbacks recordTemplates (M.fromList
        [("update",Right ([row],P.PCall (P.PGlobal "helper") [P.PRef row])),
         ("helper",Right ([row],helper))])
      checkedMap helper = Cache.evalState (Vector.vectorPlanner False M.empty columns
        (checkedRows helper) (const False) (mapSite "update")) M.empty
      checkedRecord = P.PMk 99 0 [P.PProj 1 (P.PRef row),P.PProj 0 (P.PRef row)]
  unless (case checkedMap checkedRecord >>= VPlan.spMv . fst of
            Just mp -> VPlan.mvTid mp == (99,0) && map (snd . fst) (VPlan.mvFields mp) == [[1],[0]]
            Nothing -> False) $
    error "record layout and columns must follow the checked imported helper"
  unless (checkedMap (P.PErr "unsupported helper") == Nothing) $
    error "an erased record template cannot admit an unsupported checked owner"
  -- A row's fields are worked out in order, so what comes before them all in
  -- the callback comes first in the first field, named there or not.
  let fieldsOf plan = maybe [] (map (VPlan.projectedBody . snd . snd) . VPlan.mvFields) (plan >>= VPlan.spMv . fst)
      startsWith work body = case body of P.PLet _ first _ -> first == work; _ -> False
  unless (map (startsWith division) (fieldsOf (checkedMap (P.PLet (P.KFact "unused") division checkedRecord))) == [True,False] &&
          checkedMap (P.PIf (P.PErr "strict test") checkedRecord checkedRecord) == Nothing) $
    error "record map projection must preserve discarded strict initializers and conditions"
  let temp = P.KFact "strict"
      conditionalUse = P.PIf (P.PEqInt (P.PProj 0 (P.PRef row)) 0) (P.PRef temp) (P.PInt 1)
  unless (map (startsWith division) (fieldsOf (checkedMap (P.PLet temp division (P.PMk 99 0 [P.PProj 0 (P.PRef row),conditionalUse])))) == [True,True]) $
    error "a strict division cannot be moved into a single conditional arm, nor behind an earlier field"
  -- What a callback works out once a kernel works out once: `b = a + a; c = b + b; ..`
  -- was copied into its uses, twice as much with every line. The count stops early,
  -- so that a kernel that has grown again fails here and not for lack of memory.
  let local i = P.KFact ("d" ++ show (i :: Int))
      doubling n = foldr (\i rest -> P.PLet (local (i+1)) (plus (P.PRef (local i)) (P.PRef (local i))) rest)
                     (P.PMk 99 0 [P.PRef (local n),P.PProj 1 (P.PRef row)]) [0..n-1]
      pieces e = e : P.foldPlanChildren (\x rest -> pieces x ++ rest) [] e
      within n = all (null . drop n . pieces)
      grown = fieldsOf (checkedMap (P.PLet (local 0) (P.PProj 0 (P.PRef row)) (doubling 40)))
  unless (length grown == 2 && within 200 grown) $
    error "a record map must work out a repeated local once"
  -- a helper that answers a pair, given another's answer: both copies keep their own names
  let half x y = P.PCall (P.PGlobal "helper") [x,y]
      parts = [P.KFact "left",P.KFact "right"]
      apart value inside = P.PLet (P.KFact "both") value (foldr (\(i,k) -> P.PLet k (P.PProj i (P.PRef (P.KFact "both")))) inside (zip [0..] parts))
      [left,right] = map P.PRef parts
      turning = Vector.checkedCallbacks (M.insert "helper" (["left","right"],CInt 0) recordTemplates) (M.fromList
        [("update",Right ([row],apart (half (P.PProj 0 (P.PRef row)) (P.PProj 1 (P.PRef row)))
                                   (P.PLet (P.KFact "both") (half right left) (P.PMk 99 0 [P.PProj 0 (P.PRef (P.KFact "both")),left])))),
         ("helper",Right (parts,P.PMk 1 3 [plus left right,left]))])
      turned = fieldsOf (Cache.evalState (Vector.vectorPlanner False M.empty columns turning (const False) (mapSite "update")) M.empty)
      -- the row (3, 10): the helper gives (13, 3), then (3 + 13, 3)
      worked env e = case e of
        P.PRef k -> M.lookup (P.keyName k) env
        P.PInt n -> Just n
        P.PLet k a b -> worked env a >>= \n -> worked (M.insert (P.keyName k) n env) b
        P.PApp "+" [a,b] -> (+) <$> worked env a <*> worked env b
        _ -> Nothing
  unless (map (worked (M.fromList [("$c0",3),("$c1",10)])) turned == [Just 16,Just 13]) $
    error ("a helper used twice must not read the first copy's locals: " ++ show turned)
  let swapFields = (["r"],CMk 83 0 [CProj 1 (CVar "r"),CProj 0 (CVar "r")])
      floatColumns _ _ _ = M.fromList [(0,KD),(1,KD)]
      swapPlan = vecSpec False M.empty floatColumns (M.singleton "swap" swapFields)
                   (const False) (mapSite "swap")
  unless ((swapPlan >>= VPlan.spMv . fst >>= VPlan.mvKinds) == Just [([KD],KD),([KD],KD)]) $
    error "copying a floating column must use the checked floating representation"
  let sumCall = app "+" [CVar "acc", CProj 0 (CVar "row")]
      foldSite = P.PApp "Vector.Lin.fold" [P.PGlobal "step", P.PInt 0, P.PGlobal "v"]
      foldPlan fields extra body = vecSpec False (M.singleton "step" ([Just KI,Nothing],Just KI)) fields
        (M.insert "step" (["acc","row"],body) extra) (const False) foldSite
  unless (case foldPlan columns (M.singleton "+" (["x","y"],CVar "x")) sumCall of
            Just (p,_) -> VPlan.spClosure p == S.singleton "+"
            _ -> False) $
    error "a column callback must retain a program-defined operator in its closure"
  unless (foldPlan (\_ _ _ -> M.empty) (M.singleton "+" (["x","y"],CVar "x")) sumCall == Nothing) $
    error "an unconstrained projected field without layout evidence has no raw-word ABI"
  unless (foldPlan columns M.empty (CLet "+" (CInt 0) sumCall) == Nothing) $
    error "a locally shadowed operator cannot be admitted as primitive arithmetic"
  forM_ [DirectA64 ELF HartX28, DirectX64 ELF, DirectX64 MachO, DirectRV W64 HartTp, DirectRV W32 HartTp] $ \backend -> do
    let mode = NativeMode "kernel-probe" (Just backend) False noTune False True False False
        base = case backend of DirectRV W32 _ -> rv32 {tgtPolicy=m2Policy {polProfile=Rv32}}; _ -> rv64
        target = base {tgtNative=mode}
        -- hand-built Core has no checked interface: state inc's kinds
        checked = withCheckedKinds [("inc",["c","x"],([Just KI,Just KI],Just KI))] emptyProductParameters
        emit = emitNativeUnit [] OwnershipProgram checked M.empty target False True [] M.empty (publicSymbols S.empty) S.empty
        out = emit program
    unless (null (emNativeNames out) && any ((=="opaque") . fst) (emRefusals out))
      (error "probe failed to force whole-unit refusal")
    unless (null (emNative out) && null (emData out) && null (emInstructionReports out))
      (error ("refused whole unit unexpectedly emitted a kernel: " ++ show backend))
    let supported=emit (M.delete "opaque" program)
    unless (null (emRefusals supported) && "fpr_vspec_map_inc:" `isInfixOf` unlines (emNative supported))
      (error "supported whole unit failed to emit its native kernel")
  putStrLn "Typed kernel emission: unsupported whole units refused; complete units retain kernels on all four selectors PASS"
  let floatRecord = K.RecordKernel "float-record" "original" [] False (-1,-1) [(0,KD)] (K.RecordFold "dual" KD) False
  case K.lowerRecordKernel (m2Policy {polProfile=Rv32}) M.empty floatRecord of
    Left "RV32 float record columns use boxed values" -> pure ()
    other -> error ("RV32 float record lowering must refuse boxed columns: " ++ show other)
  putStrLn "Typed record builder: explicit RV32 boxed-float refusal PASS"
  let captured = K.Kernel "pair" [KI] KI Nothing [K.Stage K.Map "f" [0]] (Just (K.SInt Add K.SLane (K.SCapture 0),0)) False
  case K.lowerKernel m2Policy M.empty captured of
    Right _ -> pure ()
    Left msg -> error ("captured SIMD builder refused: " ++ msg)
  putStrLn "Typed SIMD builder: matching Int captures admitted PASS"
  -- the new forms refuse the shapes their proofs do not cover
  let refused what = case what of Left _ -> pure (); Right _ -> error "a builder accepted a shape outside its proof"
  refused (K.lowerKernel m2Policy M.empty (K.Kernel "pair" [KD] KI Nothing [K.Stage K.Map "f" [0]] (Just (K.SInt Add K.SLane (K.SConst 1),0)) False))
  refused (K.lowerKernel m2Policy M.empty (K.Kernel "pair" [] KI Nothing [K.Stage K.Map "f" []] (Just (K.SInt Mul K.SLane (K.SConst 2),0)) False))
  refused (K.lowerKernel m2Policy M.empty captured {K.kernelSimd=Just (K.SInt Add K.SLane (K.SCapture 1),0)})
  refused (K.lowerKernel (m2Policy {polProfile=Rv32}) M.empty captured)
  refused (K.lowerKernel m2Policy M.empty (K.Kernel "strip" [KI,KI] KI (Just (1,KI)) [K.Stage K.Fold "f" [0]] Nothing True))
  refused (K.lowerRecordKernel m2Policy M.empty (K.RecordKernel "gpu" "f" [] False (-1,-1) [(0,KI),(2,KI)] (K.RecordFold "dual" KI) True))
  refused (K.lowerMapAsKernel m2Policy (K.MapAsKernel "as" "f" 8 "d"))
  putStrLn "Typed kernel builders: a mixed-capture or invalid-op SIMD pair, a captured RVV sum, a GPU pair sum off columns 0 and 1, and an eight-capture mapAs are refused PASS"
  checkColumnPlans
  checkRecordPlans

-- Refuse malformed plans before a partial list index or CFG construction.
-- These are caller-contract failures rather than manufactured ISA failures.
checkColumnPlans :: IO ()
checkColumnPlans = do
  let base = K.Kernel "column" [KI,KB,KI] KI Nothing [K.Stage K.Map "map" [0]] Nothing False
      callback name count result = I.Fn name [] result (I.BId 0)
        [I.Block (I.BId 0) [(I.VId n,I.TVal) | n <- [0..count-1]] [] (I.TRet (I.VId 0))]
      bodies = M.fromList [("map",callback "map" 2 I.TVal),
                           ("filter",callback "filter" 2 I.TVal),
                           ("fold",callback "fold" 3 I.TVal)]
      pipeline = base {K.kernelAccumulator=Just (2,KI),
        K.kernelStages=[K.Stage K.Map "map" [0],K.Stage K.Filter "filter" [1],K.Stage K.Fold "fold" [0]]}
      accept label result = case result of Right _ -> pure (); Left msg -> error (label ++ ": " ++ msg)
      reject label detail callbacks draft = case K.lowerKernel m2Policy callbacks draft of
        Left msg | detail `isInfixOf` msg -> pure ()
        other -> error (label ++ ": expected " ++ detail ++ ", got " ++ show other)
  accept "captured map/filter/fold" (K.lowerKernel m2Policy bodies pipeline)
  let badOutOfLine = M.insert "map" (callback "map" 1 I.TVal) bodies
  case K.kernelSummary m2Policy K.CallCallbacks (M.map summarize badOutOfLine) pipeline of
    Left msg | "callback interface disagrees" `isInfixOf` msg -> pure ()
    _ -> error "out-of-line pipeline accepted a mismatched callback interface"
  accept "out-of-line callbacks remain supported" (K.lowerKernel m2Policy M.empty pipeline)
  forM_ [[],[K.Map],[K.Filter],[K.Map,K.Filter],[K.Filter,K.Map]] $ \prefix -> do
    -- Fold-free and terminal-fold chains both retain their operation order.
    let stages = [K.Stage op "callback" [] | op <- prefix]
    unless (null prefix) $ accept "fold-free admission" (Plan.checkKernel m2Policy M.empty
      base {K.kernelStages=stages})
    accept "terminal-fold admission" (Plan.checkKernel m2Policy M.empty
      base {K.kernelAccumulator=Just (2,KI),K.kernelStages=stages++[K.Stage K.Fold "callback" []]})
  reject "negative capture" "capture slot" M.empty base {K.kernelStages=[K.Stage K.Map "map" [-1]]}
  reject "past-end capture must not read the vector slot" "capture slot" M.empty base {K.kernelStages=[K.Stage K.Map "map" [3]]}
  reject "negative accumulator" "accumulator slot" M.empty pipeline {K.kernelAccumulator=Just (-1,KI)}
  reject "past-end accumulator" "accumulator slot" M.empty pipeline {K.kernelAccumulator=Just (3,KI)}
  reject "accumulator kind" "accumulator kind disagrees" M.empty pipeline {K.kernelAccumulator=Just (2,KD)}
  reject "Boolean accumulator" "unsupported accumulator kind" M.empty pipeline {K.kernelAccumulator=Just (1,KB)}
  reject "fold lacks accumulator" "single terminal fold" M.empty base {K.kernelStages=[K.Stage K.Fold "fold" []]}
  reject "accumulator lacks fold" "single terminal fold" M.empty base {K.kernelAccumulator=Just (2,KI)}
  reject "nonterminal fold" "single terminal fold" M.empty pipeline {K.kernelStages=reverse (K.kernelStages pipeline)}
  reject "multiple folds" "single terminal fold" M.empty pipeline {K.kernelStages=[K.Stage K.Fold "fold" [],K.Stage K.Fold "fold" []]}
  reject "empty stages" "empty stage list" M.empty base {K.kernelStages=[]}
  reject "empty kernel symbol" "empty kernel symbol" M.empty base {K.kernelSymbol=""}
  reject "empty callback" "empty callback symbol" M.empty base {K.kernelStages=[K.Stage K.Map "" []]}
  reject "entry limit" "entry arity" M.empty base {K.kernelCaptures=replicate 64 KI}
  reject "callback limit" "callback arity" M.empty base {K.kernelStages=[K.Stage K.Map "map" (replicate 64 0)]}
  reject "callback arity mismatch" "callback interface" (M.singleton "map" (callback "map" 1 I.TVal)) base
  reject "callback result mismatch" "callback interface" (M.singleton "map" (callback "map" 2 I.TInt)) base
  reject "callback parameter mismatch" "callback interface" (M.singleton "map"
    (I.Fn "map" [] I.TVal (I.BId 0) [I.Block (I.BId 0) [(I.VId 0,I.TInt),(I.VId 1,I.TVal)] [] (I.TRet (I.VId 1))])) base
  reject "callback entry missing" "callback interface" (M.singleton "map"
    ((callback "map" 2 I.TVal) {I.fnEntry=I.BId 1})) base
  reject "undefined callback operand refused before copying" "is never defined" (M.singleton "map"
    ((callback "map" 2 I.TVal) {I.fnBlocks=[I.Block (I.BId 0) [(I.VId 0,I.TVal),(I.VId 1,I.TVal)] [] (I.TRet (I.VId 99))]})) base
  reject "invalid callback edge refused before copying" "compiler error:" (M.singleton "map"
    ((callback "map" 2 I.TVal) {I.fnBlocks=[I.Block (I.BId 0) [(I.VId 0,I.TVal),(I.VId 1,I.TVal)] [] (I.TBr (I.BId 99) [])]})) base
  let pair = K.Kernel "pair" [KI] KI Nothing [K.Stage K.Map "map" [0]] (Just (K.SLane,-1)) False
  reject "negative SIMD fuel" "negative SIMD callback fuel" M.empty pair
  reject "overflowing SIMD fuel" "overflowing SIMD callback fuel" M.empty pair {K.kernelSimd=Just (K.SLane,maxBound)}
  reject "RVV cannot capture its initial accumulator" "capture-free Int fold" M.empty
    (K.Kernel "sum" [KI] KI (Just (0,KI)) [K.Stage K.Fold "fold" [0]] Nothing True)
  let runtime = [(K.Map,"Vector.Lin.map","fpr_vec_map",2),(K.Filter,"Vector.Lin.filter","fpr_vec_filter",2),
                 (K.Fold,"Vector.Lin.fold","fpr_vec_fold",3)]
  forM_ runtime $ \(op,name,symbol,arity) -> do
    let c=Plan.stageFallback op
    unless (I.calleeName c==name && I.calleeKind c==I.Foreign symbol && I.calleeParams c==replicate arity I.TVal
      && I.calleeResult c==I.TVal) (error "column fallback ABI changed")
  putStrLn "Checked column plans: stage order, captures, accumulators, callback interfaces, fuel and runtime ABI PASS"

checkRecordPlans :: IO ()
checkRecordPlans = do
  let callback name count = I.Fn name [] I.TVal (I.BId 0)
        [I.Block (I.BId 0) [(I.VId n,I.TVal) | n <- [0..count-1]] [] (I.TRet (I.VId 0))]
      filtering = K.RecordKernel "filter" "original" [] False (-1,-1) [(0,KI),(2,KD)] (K.RecordFilter "predicate") False
      folding = filtering {K.recordSymbol="fold",K.recordCaptures=[KB],K.recordOperation=K.RecordFold "sum" KI}
      mapping = K.RecordKernel "map" "original" [] True (-1,-1) [(0,KI),(1,KD)]
        (K.RecordMap [] [K.RowCall "left" [K.CaptureField 0,K.RowColumn 1,K.RowColumn 0],K.RowCall "right" [K.CaptureField 1,K.RowColumn 1]]) False
      bodies = M.fromList [("predicate",callback "predicate" 2),("sum",callback "sum" 4),
                           ("left",callback "left" 3),("right",callback "right" 2)]
      accept label result = case result of Right _ -> pure (); Left msg -> error (label ++ ": " ++ msg)
      reject label detail callbacks draft = case K.lowerRecordKernel m2Policy callbacks draft of
        Left msg | detail `isInfixOf` msg -> pure ()
        other -> error (label ++ ": expected " ++ detail ++ ", got " ++ show other)
  forM_ [filtering,folding,mapping] $ \draft -> do
    accept "checked record callback interface" (K.lowerRecordKernel m2Policy bodies draft)
    accept "generated record callback calls" (K.lowerRecordKernel m2Policy M.empty draft)
  let constant = I.Fn "constant" [] I.TVal (I.BId 0)
        [I.Block (I.BId 0) [] [I.Instr (Just (I.VId 0,I.TInt)) (I.OConstInt 7),
          I.Instr (Just (I.VId 1,I.TVal)) (I.OTag (I.VId 0))] (I.TRet (I.VId 1))]
  accept "nullary record field callback" (K.lowerRecordKernel m2Policy (M.singleton "constant" constant)
    mapping {K.recordHasCapture=False,K.recordColumns=[(0,KI)],K.recordOperation=K.RecordMap [] [K.RowCall "constant" []]})
  reject "no columns" "invalid typed record column plan" M.empty filtering {K.recordColumns=[]}
  reject "negative column" "invalid typed record column plan" M.empty filtering {K.recordColumns=[(-1,KI)]}
  reject "duplicate column kinds" "duplicate record column" M.empty filtering {K.recordColumns=[(0,KI),(0,KD)]}
  reject "column count arithmetic overflow" "column count exceeds" M.empty filtering {K.recordColumns=[(maxBound,KI)]}
  reject "scalar record filter captures" "record filter must be capture-free" M.empty filtering {K.recordCaptures=[KI]}
  reject "tuple flag on a fold" "capture tuple flag" M.empty folding {K.recordHasCapture=True}
  reject "tuple flag on a filter" "record filter must be capture-free" M.empty filtering {K.recordHasCapture=True}
  reject "map reads missing tuple" "absent capture tuple" M.empty mapping {K.recordHasCapture=False}
  reject "map scalar entry captures" "not scalar entry captures" M.empty mapping {K.recordCaptures=[KI]}
  reject "map unknown input column" "record map field plan" M.empty mapping {K.recordOperation=K.RecordMap [] [K.RowCall "left" [K.RowColumn 9],K.RowCall "right" [K.RowColumn 1]]}
  reject "map projection displacement" "projection exceeds" M.empty mapping {K.recordOperation=K.RecordMap [] [K.RowCall "left" [K.CaptureField 268435455,K.RowColumn 0],K.RowCall "right" [K.RowColumn 1]]}
  reject "row temporary cannot reference itself" "unavailable temporary" M.empty
    mapping {K.recordOperation=K.RecordMap [K.RowCall "t" [K.RowTemp 0]] [K.RowCall "a" [],K.RowCall "b" []]}
  let col = P.PRef (P.KFact "$c0")
      cond = P.PApp "<" [P.PApp "/" [P.PInt 9,col],P.PInt 0]
      guardWork = P.PIf cond (P.PBool True) (P.PBool True)
      value = P.PIf cond (P.PInt 10) (P.PInt 20)
      first = P.PLet (P.KFact "$shapeTest") guardWork value
      field expr = (([],[0]),(["$c0"],VPlan.Projected expr S.empty))
      schedule shadows a b = mapCalls "field" shadows [field a,field b]
  case schedule S.empty first value of
    ([K.RowCall binding [K.RowColumn 0]],[K.RowCall _ [K.RowTemp 0],K.RowCall _ [K.RowTemp 0]],defs)
      | Just (_,P.PIf test (P.PInt 0) (P.PInt 1)) <- M.lookup binding defs, test == cond -> pure ()
    _ -> error "the first possibly trapping comparison must run exactly once before both outputs"
  case schedule (S.singleton "/") first value of
    ([],_,_) -> pure ()
    _ -> error "shared row condition called a shadowed primitive"
  case schedule S.empty (P.PLet (P.KFact "$shapeTest") guardWork (P.PInt 1)) (P.PInt 2) of
    ([],_,_) -> pure ()
    _ -> error "a discarded strict condition was removed"
  reject "map output coverage" "record map field plan" M.empty mapping {K.recordColumns=[(0,KI),(2,KD)]}
  reject "record entry limit" "entry arity" M.empty folding {K.recordCaptures=replicate 63 KI}
  reject "record callback limit" "callback arity" M.empty filtering {K.recordColumns=[(n,KI) | n <- [0..64]]}
  reject "record callback interface" "callback interface" (M.singleton "predicate" (callback "predicate" 1)) filtering
  reject "undefined record callback operand" "is never defined" (M.singleton "predicate"
    ((callback "predicate" 2) {I.fnBlocks=[I.Block (I.BId 0) [(I.VId 0,I.TVal),(I.VId 1,I.TVal)] [] (I.TRet (I.VId 99))]})) filtering
  let as = K.MapAsKernel "as" "original" 7 "i,d"
      rejectAs detail draft = case K.lowerMapAsKernel m2Policy draft of
        Left msg | detail `isInfixOf` msg -> pure ()
        other -> error ("mapAs: expected " ++ detail ++ ", got " ++ show other)
  accept "seven-capture mapAs boundary" (K.lowerMapAsKernel m2Policy as)
  rejectAs "at most seven captures" as {K.mapAsCaptures= -1}
  rejectAs "at most seven captures" as {K.mapAsCaptures=8}
  rejectAs "empty kernel/original symbol" as {K.mapAsSymbol=""}
  rejectAs "empty kernel/original symbol" as {K.mapAsOriginal=""}
  putStrLn "Checked record/layout plans: callback interfaces, columns, tuple captures, entry limits and mapAs boundaries PASS"
