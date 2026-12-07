import ExportPlans (checkExports)
import Core.Syntax
import Core.Opt.Pipeline
import Core.Opt.ProductParameters (emptyProductParameters, withCheckedKinds)
import Core.Opt.PairReturns (productWorkerWidth)
import qualified Control.Monad.State.Lazy as Cache
import Core.Opt.Vector (callbacksFor, vecSpec, vectorPlanner, pipelinePlan)
import Core.Opt.Vector.Plan
import Core.Primitives
import Compiler.DataLayout (Kind(..))
import Control.Monad (unless, forM_)
import Control.Exception (ErrorCall(..), evaluate, try)
import Workers (Agreement(..), scalarWorkersWith)
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Data.ByteString.Lazy as B
import Data.Binary (encode, decode)
import Numeric (showHex)

check :: String -> Bool -> IO ()
check label ok = unless ok (error label)
app n = foldl CApp (CVar n)
right = either error id
failed (Left _) = True
failed _ = False
none = OptimizationOptions False False

main = do
  checkExports
  -- The scalar worker of a checked Int loop (Workers, as the signature
  -- bridge reads it; the erased pipeline no longer makes it).
  let v=CVar
      sumBody=CIf (app "==" [v "n",CInt 0]) (v "a")
        (app "sum" [app "-" [v "n",CInt 1],app "+" [v "a",v "n"]])
      source=M.singleton "sum" (["n","a"],sumBody)
      opts=none {optNormalize=True,optReuse=True}
      result=right (optimizeCore opts source)
      worker="$worker.scalar.sum"
  check "the erased pipeline makes no scalar worker" (M.notMember worker (optimizedProgram result))
  check "public entry retained" (fst (optimizedProgram result M.! "sum")==["n","a"])
  -- Signature bridge: checked kinds are the only source of worker signatures
  let bridge ck prog=scalarWorkersWith (M.fromList ck) prog
      counts (_,_,a)=agreed a
      sigsOf (_,s,_)=s
      intSum=[("sum",([Just KI,Just KI],Just KI))]
  check "bridge: checked Int signature is the authority" (counts (bridge intSum source)==1)
  check "bridge: the checked signature is the worker signature" (M.lookup worker (sigsOf (bridge intSum source))==Just ([KI,KI],KI))
  let noWorker ck=counts (bridge ck source)==0 && M.null (sigsOf (bridge ck source))
  check "bridge: a non-raw checked parameter has no worker" (noWorker [("sum",([Nothing,Just KI],Just KI))])
  check "bridge: no checked interface has no worker" (noWorker [])
  check "bridge: an arity mismatch has no worker" (noWorker [("sum",([Just KI],Just KI))])
  conflict <- try (evaluate (agreed (let (_,_,a)=bridge [("sum",([Just KB,Just KI],Just KI))] source in a)))
  check "bridge: checked kinds the body contradicts stop the compile (sum)" (case conflict of
    Left (ErrorCall msg) -> "signature bridge" `isInfixOf` msg
    Right _ -> False)
  -- n is returned and passed along but never constrained: the checked Int
  -- signature admits it once the body is verified under it.
  let carryBody=CIf (app "==" [v "k",CInt 0]) (v "n") (app "carry" [v "n",app "-" [v "k",CInt 1]])
      carry=M.singleton "carry" (["n","k"],carryBody)
      carried=bridge [("carry",([Just KI,Just KI],Just KI))] carry
  check "bridge: a pass-through component is counted" (counts carried==1)
  check "bridge: a checked-only component gets its worker" (M.lookup "$worker.scalar.carry" (sigsOf carried)==Just ([KI,KI],KI))
  check "bridge: a pass-through Bool is admitted" (counts (bridge [("carry",([Just KB,Just KI],Just KB))] carry)==1)
  -- n is returned, so a checked Int result with a Bool n cannot be verified
  unverified <- try (evaluate (agreed (let (_,_,a)=bridge [("carry",([Just KB,Just KI],Just KI))] carry in a)))
  check "bridge: checked kinds the body contradicts stop the compile" (case unverified of
    Left (ErrorCall msg) -> "cannot be verified" `isInfixOf` msg
    Right _ -> False)
  check "named pass order" (map passName (optimizationReports result)==
    [NormalizeForReuse,BuildStrings])
  check "pass activation" (map passEnabled (optimizationReports result)==[True,True])
  check "missing function refused" (failed (verifyPassResult source M.empty))
  check "entry arity drift refused" (failed (verifyPassResult source (M.singleton "sum" (["n"],CInt 0))))
  check "duplicate parameters refused" (failed (optimizeCore none (M.singleton "f" (["x","x"],v "x"))))
  -- Preserve the established opt-out: normalization belongs to reuse here.
  let aliases=M.singleton "entry" (["x"],CLet "alias" (v "x") (v "alias"))
      disabled=right (optimizeCore (none {optNormalize=True}) aliases)
      normalized=right (optimizeCore (none {optNormalize=True,optReuse=True}) aliases)
  check "reuse opt-out retains Core" (optimizedProgram disabled==aliases)
  check "reuse input is normalized" (snd (optimizedProgram normalized M.! "entry")==v "x")
  check "a disabled pipeline says nothing" (null (optimizationNotes disabled))
  -- Batched fuel ticks are decided after lowering (Codegen.Placement, tests/Placement.hs).
  -- Return twins are made on typed Core (tests/TypedProductReturns.hs);
  -- the naming contract with lowering is what is left here.
  check "unary return workers retain the ordinary tagged-value convention"
    (productWorkerWidth "$worker.ret1.product" == Nothing)
  check "a return twin's name carries its width" (productWorkerWidth "$worker.ret3.product" == Just 3)
  -- Typed operation payloads: mixed pipelines retain stage/capture order.
  let callbacks=M.fromList [("inc",(["x"],app "+" [v "x",CInt 1])),
                            ("pos",(["x"],app ">" [v "x",CInt 0]))]
      expr=app "Vec.map" [v "inc",app "Vec.filter" [v "pos",v "xs"]]
      callbackKinds=M.fromList [("inc",([Just KI],Just KI)),("pos",([Just KI],Just KB))]
      (plan,args)=maybe (error "pipeline admission") id (pipelinePlan callbackKinds (callbacksFor callbacks) (=="xs") expr)
      expected="pipeline@PipePlan {pipeStages = [(\"filter\",\"pos\",[]),(\"map\",\"inc\",[])], pipeElement = KI, pipeAccumulator = Nothing}"
  check "typed pipeline stages" (case spOp plan of
    FusedPipeline p -> pipeStages p==[(Filter,"pos",[]),(Map,"inc",[])]
    _ -> False)
  check "entry vector order" (args==[v "xs"])
  check "existing symbol serialization" (operationKey (spOp plan)==expected)
  check "shadowed primitive declines" (case pipelinePlan callbackKinds (callbacksFor callbacks) (`elem` ["xs","Vec.map"]) expr of Nothing->True; _->False)
  let mapInc name = app "Vec.map" [v "inc", v name]
      noColumns _ _ _ = M.empty
      choose local site = Cache.evalState (vectorPlanner False callbackKinds noColumns (callbacksFor callbacks) (=="sourceInput") (mapInc "sourceInput") >> vectorPlanner False callbackKinds noColumns (callbacksFor callbacks) local site) M.empty
  check "a shared callback plan binds the current typed operand"
    (case choose (=="typedInput") (mapInc "typedInput") of
       Just (p,as) -> spOp p == ScalarOp Map && as == [v "typedInput"]
       _ -> False)
  check "a shared callback plan respects a shadowing binder at the use site"
    (choose (=="inc") (mapInc "typedInput") == Nothing)
  let foldCallbacks = M.insert "sum" (["a","b"],app "+" [v "a",v "b"]) callbacks
      foldKinds = M.insert "sum" ([Just KI,Just KI],Just KI) callbackKinds
      mapped = mapInc "xs"
      foldMap program = vecSpec True foldKinds noColumns program (=="xs")
        (app "Vec.fold" [v "sum",CInt 0,mapped])
  check "writeback fold fuses the primitive map"
    (case foldMap foldCallbacks of
       Just (p,_) -> spOp p == WritebackFold "inc"
       _ -> False)
  check "writeback fold preserves a user-defined Vec.map"
    (case foldMap (M.insert "Vec.map" (["f","xs"],v "xs") foldCallbacks) of
       Just (p,operands) -> spOp p == ScalarOp Fold && operands == [CInt 0,mapped]
       _ -> False)
  let divides = (["a","b"],app "/" [v "a",v "b"])
      shadowPlus = M.insert "+" divides foldCallbacks
      recursiveInc = M.insert "inc" (["x"],app "inc" [v "x"]) foldCallbacks
      separateFold program = case foldMap program of
        Just (p,operands) -> spOp p == ScalarOp Fold && operands == [CInt 0,mapped]
        _ -> False
  check "mixed fusion inspects a shadowing arithmetic definition"
    (pipelinePlan callbackKinds (callbacksFor shadowPlus) (=="xs") expr == Nothing)
  check "writeback fusion preserves division inside a shadowing definition" (separateFold shadowPlus)
  check "writeback fusion preserves evaluation order for recursive stages" (separateFold recursiveInc)
  check "writeback fusion preserves explicit failure order"
    (separateFold (M.insert "inc" (["x"],CErr "bad element") foldCallbacks))
  check "layout payload survives punctuation" (operationKey (LayoutMap "a@b")=="mapAs@a@b")
  let layoutExpr=app "Vec.mapAs" [CStr "a@b",v "inc",v "xs"]
  check "layout plan has typed payload" (case vecSpec False M.empty noColumns callbacks (=="xs") layoutExpr of
    Just (p,_) -> spOp p==LayoutMap "a@b"
    _ -> False)
  -- A callback that only moves its argument constrains nothing; its kinds
  -- come from the checked interface or it has no raw-word kernel.
  let pickProg=M.fromList [("pick",(["acc","x"],v "x"))]
      foldExpr=app "Vec.fold" [v "pick",CInt 0,v "xs"]
      kindsWith ck=fmap (spKinds . fst) (vecSpec False (M.fromList ck) noColumns pickProg (=="xs") foldExpr)
  check "vector callback: no checked interface, no kernel" (kindsWith []==Nothing)
  check "vector callback: checked F64 kinds are the authority"
    (kindsWith [("pick",([Just KD,Just KD],Just KD))]==Just (Just ([KD,KD],KD)))
  check "vector callback: an incomplete checked signature has no kernel"
    (kindsWith [("pick",([Nothing,Just KD],Just KD))]==Nothing)
  check "vector callback: checked kinds the body contradicts have no kernel"
    (fmap (spKinds . fst) (vecSpec False (M.fromList [("inc",([Just KD],Just KD))]) noColumns callbacks (=="xs")
      (app "Vec.map" [v "inc",v "xs"]))==Nothing)
  check "float primitive inventory" ("F32.+" `elem` fPrimsOf Float32 && "F64.+" `notElem` fPrimsOf Float32)
  -- A checked-in byte oracle made from the previous FPRISC.Core definition.
  -- Every constructor appears, including Unicode and multi-byte integers.
  let nodes=[CVar "x",CInt (-12345678901234567890),CStr "λ\n",CApp (v "f") (CInt 1),
             CLam ["x"] (v "x"),CLet "x" (CInt 3) (v "x"),CIf (v "c") (CInt 1) (CInt 0),
             CMk 12 2 [v "x"],CTagEq 12 2 (v "x"),CProj 3 (v "x"),CErr "bad"]
      bytes=encode nodes
      hex=concatMap (\b -> let s=showHex b "" in if length s==1 then '0':s else s) (B.unpack bytes)
  oracle<-readFile "tests/core-binary-v1.hex"
  check "Core Binary cache compatibility" (hex==concat (lines oracle))
  check "Core Binary roundtrip" ((decode bytes :: [Core])==nodes)
  check "lexical shadowing" (freeVars (CLet "x" (v "outside") (CLam ["outside"] (v "x")))==["outside"])
  check "occurs respects lambda binder" (not (occurs "x" (CLam ["x"] (v "x"))))
  let reference e=case e of
        CVar n->[n]
        CApp a b->reference a++reference b
        CLam ps b->filter (`notElem` ps) (reference b)
        CLet n a b->reference a++filter (/=n) (reference b)
        CIf c t f->reference c++reference t++reference f
        CMk _ _ fs->concatMap reference fs
        CTagEq _ _ x->reference x
        CProj _ x->reference x
        _->[]
      generated 0 n=CVar (["x","y","z"]!!(n `mod` 3))
      generated depth n=let { a=generated (depth-1) (n*5+1); b=generated (depth-1) (n*7+3);
                             name=["x","y","z"]!!(n `mod` 3) }
                       in case n `mod` 8 of
                         0->CLet name a b
                         1->CLam [name,"x"] a
                         2->CApp a b
                         3->CIf a b (CVar name)
                         4->CMk 9 0 [a,b,CVar name]
                         5->CTagEq 9 0 a
                         6->CProj 0 a
                         _->CVar name
  check "free occurrences preserve order, duplicates and lexical scope"
    (all (\e->freeVars e==reference e) (nodes++[generated 6 n | n<-[0..255]]))
  putStrLn "Core pipeline: ABI checks, pass ordering, typed vector plans and Binary compatibility passed"
