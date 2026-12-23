-- Intent: the loops compiled code runs over a whole column (`lowerKernel`: map,
-- filter, fold and their fusions; `lowerRecordKernel`: columns of records;
-- `lowerMapAsKernel`: a new column kind). A descriptor guard sends any other
-- shape to runtime/vec.c, and an Int result that is not small is stored there
-- (`storeInt`), so a loop answers what the C entry would. Codegen.VectorRead has
-- the single reads and stores.
-- Column kernels are ordinary typed CFGs. No target registers or assembly
-- enter this module. The only memory operations follow descriptor guards;
-- the hosted/loaded-app profiles have non-moving storage across safepoints.
module Codegen.Kernel (CallbackInlining(..), Kernel(..), Stage(..), ElementOp(..), RecordKernel(..), RecordOp(..), RowCall(..), RowArg(..), MapAsKernel(..), SimdExpr(..), kernelCallbackSummaries, simdCallback, sumCallback, lowerKernel, lowerRecordKernel, lowerMapAsKernel, kernelSummary, recordKernelSummary, mapAsKernelSummary) where

import Codegen.IR
import Codegen.Summary (Summary, summarize, carry, summaryFn)
import Codegen.InlineCalls (inlineGeneratedCalls)
import Codegen.Target.Common (mangleName, halCallee)
import Codegen.Placement (fuelTick)
import Codegen.Policy
import Compiler.VectorABI
import Codegen.Kernel.Plan
import Codegen.Verify
import qualified Codegen.Simplify as Simplify
import Compiler.DataLayout (Kind(..))
import Codegen.VectorRead (wideningEntry)
import Codegen.Builder (L, buildFunction, fresh, freshB, open, close, emit, emitDo, chill)
import Control.Monad (forM, forM_, unless, when, foldM, guard)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Control.Monad.State.Strict as State

-- the runtime's column kind descriptor byte (vec.c: 'i' 1, 'd' 3, 's' 7, boxed 0)
kindByteOf :: Kind -> Integer
kindByteOf k = case k of KI -> intKind; KD -> f64Kind; KS -> f32Kind; KB -> 0

callbackSymbol :: Name -> String
callbackSymbol n = "fpr_tkfn_" ++ mangleName n

kernelCallbackSummaries :: M.Map Name Summary -> M.Map Name Summary
kernelCallbackSummaries program = M.map (\facts -> carry facts (convert (summaryFn facts))) program
  where
    callee c | calleeKind c == Local, M.member (calleeName c) program = c {calleeKind = Generated (callbackSymbol (calleeName c))}
             | otherwise = c
    operation (OArith o a b) = OKernelArith o a b
    operation (OCall c args) = OCall (callee c) args
    operation op = op
    term (TTailCall c args) = TTailCall (callee c) args
    term t = t
    convert fn = fn {fnName = "$vkernel:" ++ callbackSymbol (fnName fn),
      fnBlocks = [b {bInstrs = [Instr d (operation op) | Instr d op <- bInstrs b], bTerm = term (bTerm b)} | b <- fnBlocks fn]}

data SimdWork = SimdWork { fuelTicks :: !Int, intOperations :: !Int, visited :: !Int }
type SimdValue = (SimdExpr,Int) -- expression and its scratch register demand
type SimdCheck = State.StateT SimdWork Maybe

-- Recognise the pair loop on the scalar CFG that the kernel will actually
-- call. VIds are scoped per invocation, so a helper cannot capture a
-- caller's parameter. Unknown instructions and control flow keep that CFG.
simdCallback :: Bool -> Int -> Kind -> Program -> Name -> Int -> Maybe (SimdExpr, Int)
simdCallback fuel registers kind program root captures = do
  let inputs = map SCapture [0..captures-1] ++ [SLane]
  ((result,demand),work) <- State.runStateT
    (invoke S.empty root [(e,simdRegisters e) | e<-inputs]) (SimdWork 0 0 0)
  guard (not fuel || fuelTicks work>=1)
  guard (kind/=KI || intOperations work==1)
  guard (demand<=registers)
  either (const Nothing) Just (simdExprOk (kind==KI) result)
  pure (result,max 0 (fuelTicks work-1))
  where
    invoke :: S.Set Name -> Name -> [SimdValue] -> SimdCheck SimdValue
    invoke active name args = do
      State.lift (guard (S.size active<12 && S.notMember name active))
      fn <- State.lift (M.lookup name program)
      block <- case fnBlocks fn of
        [b] | bId b==fnEntry fn && length (bParams b)==length args -> pure b
        _ -> State.lift Nothing
      let path=S.insert name active
          call env callee vs = do
            State.lift (guard (calleeKind callee==Generated (callbackSymbol (calleeName callee))))
            inputs <- State.lift (traverse (`M.lookup` env) vs)
            invoke path (calleeName callee) inputs
          step env (Instr dst op) = do
            work<-State.get
            State.lift (guard (visited work<128))
            State.put work {visited=visited work+1}
            let readValue v=State.lift (M.lookup v env)
                binary make a b=do
                  (x,n)<-readValue a
                  (y,m)<-readValue b
                  State.lift (guard (n+m+1<=registers))
                  pure (make x y,n+m+1)
                intOp :: ArithOp -> VId -> VId -> SimdCheck SimdValue
                intOp op a b=do
                  State.lift (guard (kind==KI && op `elem` [Add,Sub]))
                  State.modify' (\w->w {intOperations=intOperations w+1})
                  binary (SInt op) a b
                tick :: Int -> SimdCheck (M.Map VId SimdValue)
                tick n=State.modify' (\w->w {fuelTicks=fuelTicks w+n}) >> pure env
            case (dst,op) of
              (Nothing,OStackCheck) -> pure env
              (Nothing,OSafepoint) -> tick 1
              (Nothing,OSafepointN n) | n>0 && n<=128 -> tick n
              (Just (v,_),_) -> do
                val <- case op of
                  OConstInt n | kind==KI -> pure (SConst n,1)
                  OBits n | kind==KD -> pure (SConst n,1)
                  OTag x | kind==KI -> readValue x
                  OUntag x | kind==KI -> readValue x
                  OArithVal k a b -> intOp k a b
                  OKernelArith k a b -> intOp k a b
                  OArithU k a b -> intOp k a b
                  OFloatBin k a b | kind==KD && k `elem` [FAdd,FSub,FMul] -> binary (SFloat k) a b
                  OCall c vs -> call env c vs
                  _ -> State.lift Nothing
                pure (M.insert v val env)
              _ -> State.lift Nothing
      env<-foldM step (M.fromList (zip (map fst (bParams block)) args)) (bInstrs block)
      case bTerm block of
        TRet v -> State.lift (M.lookup v env)
        TTailCall c vs -> call env c vs
        _ -> State.lift Nothing

-- The RVV strip accepts exactly one addition of the accumulator and lane.
-- Use the same SSA inspection as a two-lane map, including strict work.
sumCallback :: Bool -> Program -> Name -> Bool
sumCallback fuel program name = case simdCallback fuel 2 KI program name 1 of
  Just (SInt Add SLane (SCapture 0),0) -> True
  Just (SInt Add (SCapture 0) SLane,0) -> True
  _ -> False

freshParam :: Ty -> L (VId,Ty)
freshParam ty = do
  v <- fresh
  pure (v,ty)

constant :: Integer -> L VId
constant = emit TInt . OConstInt
assertGuard :: BId -> VId -> L ()
assertGuard fallback pred = do next <- freshB; close (TCondBr pred next [] fallback []); open next []
load :: Ty -> VId -> Int -> L VId
load ty a off = emit ty (OLoad ty a off)

-- An Int column's cell takes the callback's answer. An Int has no largest value,
-- so the answer may be a T_BIGINT, which is no raw word: the runtime stores that
-- one and makes the column wide (runtime/vec_layout.h). The loop goes on as it
-- is: it reads only rows it has not written, and those are still small.
storeInt :: VId -> VId -> VId -> VId -> VId -> L ()
storeInt vec column row dest word = do
  small <- emit TPred (OIsInt word)
  raw <- freshB; large <- freshB; stored <- freshB
  chill large
  close (TCondBr small raw [] large [])
  open raw []
  emit TInt (OUntag word) >>= emitDo . OStore TInt dest 0
  close (TBr stored [])
  open large []
  _ <- emit TVal (OCall (Callee wideningEntry (Foreign wideningEntry) [TInt,TInt,TVal,TVal] TVal) [column,row,word,vec])
  close (TBr stored [])
  open stored []

-- Callback calls use the generated ABI even when the target is too large
-- to inline. Ordinary and record kernels splice their eligible sites together
-- once the enclosing CFG is available.
callback :: Name -> [VId] -> L VId
callback name args = emit TVal (OCall (Callee name (Generated (callbackSymbol name)) (replicate (length args) TVal) TVal) args)

data CallbackInlining = InlineCallbacks | CallCallbacks

finishKernel :: Policy -> CallbackInlining -> VerifiedProgram -> String -> Int -> ([VId] -> L ()) -> Either String Summary
finishKernel policy inlining verified symbol arity build = do
  let params = [('a' : show i,TVal) | i <- [0..arity-1]]
  kernel <- buildFunction policy ("$vkernel:" ++ symbol) params TVal
    (\_ args -> build (map fst args))
  let small fn = sum (map (length . bInstrs) (fnBlocks fn)) <= 80
      callbackFacts = verifiedSummaries verified
      inlineFacts = case inlining of
        InlineCallbacks -> callbackFacts
        CallCallbacks -> M.empty
      callbacks = M.map summaryFn inlineFacts
      candidates = M.filter (small . summaryFn) inlineFacts
      resolve c | calleeKind c == Generated (callbackSymbol (calleeName c)) = M.lookup (calleeName c) candidates
                | otherwise = Nothing
      initial = summarize kernel
      expanded = if M.null candidates then initial else inlineGeneratedCalls resolve initial
      withKernel facts = M.insert (fnName kernel) facts callbackFacts
      checked = either (Left . ("compiler error: " ++)) Right
  expandedProgram <- checked (recheckSummaries verified (withKernel expanded))
  (simplified,_) <- checked (Simplify.simplifySummary (Simplify.policyOptions policy) callbacks expanded)
  _ <- checked (recheckSummaries expandedProgram (withKernel simplified))
  pure simplified

lowerKernel :: Policy -> Program -> Kernel -> Either String Fn
lowerKernel policy callbacks k = summaryFn <$> kernelSummary policy InlineCallbacks (M.map summarize callbacks) k

kernelSummary :: Policy -> CallbackInlining -> M.Map Name Summary -> Kernel -> Either String Summary
kernelSummary policy inlining callbacks k = checkKernel policy callbacks k >>= lowerCheckedKernel inlining

lowerCheckedKernel :: CallbackInlining -> CheckedKernel -> Either String Summary
lowerCheckedKernel inlining plan = finishKernel policy inlining callbacks (kernelSymbol k) (length (kernelCaptures k) + 1) build
  where
    (policy,callbacks,k) = kernelInput plan
    stages = kernelStages k
    w = if policyWidth policy == W32 then 4 else 8
    elemTy = if kernelElement k == KI then TInt else TVal
    build args = do
      fallback <- freshB
      -- Integer captures/accumulator have runtime guards; float captures
      -- rely on the checked callback signature.
      forM_ (zip args (kernelCaptures k)) $ \(a,ty) -> case ty of
        KI -> emit TPred (OIsInt a) >>= assertGuard fallback
        KB -> do
          p <- emit TPred (OTagTest 1 0 a)
          yes <- freshB; checkTrue <- freshB
          close (TCondBr p yes [] checkTrue [])
          open checkTrue []
          emit TPred (OTagTest 1 1 a) >>= assertGuard fallback
          close (TBr yes []); open yes []
        _ -> pure ()
      let vec = last args
      emit TPred (OTagTest vectorTypeId (if kernelElement k == KI then 1 else 4) vec) >>= assertGuard fallback
      addr <- emit TAddr (OAddress vec)
      kinds <- load TAddr addr (kindsOffset w)
      kind <- emit TInt (OLoadByte kinds 0)
      want <- constant (kindByteOf (kernelElement k))
      emit TPred (OCmp Eq kind want) >>= assertGuard fallback
      count <- load TInt addr 8
      zero <- constant 0; one <- constant 1
      acc0 <- maybe (emit TVal (ONullary 0 0)) (pure . (args !!) . fst) (kernelAccumulator k)
      done <- freshB; setup <- freshB; loop <- freshB; body <- freshB; next <- freshB
      resultAcc <- freshParam TVal; resultKept <- freshParam TInt
      empty <- emit TPred (OCmp Eq count zero)
      close (TCondBr empty done [acc0,zero] setup [])
      open setup []
      cols <- load TAddr addr (columnsOffset w)
      col <- load TAddr cols 0
      base <- load TAddr col (columnBaseOffset w)
      i <- freshParam TInt; kept <- freshParam TInt; acc <- freshParam TVal
      (iStart,accStart) <- case (kernelSimd k, kernelRvvSum k) of
        (Just simd,_) -> simdPrefix args base count zero acc0 simd
        (_,True) -> rvvPrefix base count zero acc0
        _ -> pure (zero,acc0)
      close (TBr loop [iStart,iStart,accStart])
      open loop [i,kept,acc]
      more <- emit TPred (OCmp Lt (fst i) count)
      close (TCondBr more body [] done [fst acc,fst kept])
      open body []
      cursor <- emit TAddr (OIndex base (fst i))
      raw <- load elemTy cursor 0
      element <- if elemTy == TInt then emit TVal (OTag raw) else pure raw
      nextKept <- freshParam TInt; nextAcc <- freshParam TVal
      let step (el,a) (Stage op f caps) = do
            out <- callback f (map (args !!) caps ++ (if op == Fold then [a,el] else [el]))
            case op of
              Filter -> do
                keep <- emit TPred (OTruth out)
                pass <- freshB
                close (TCondBr keep pass [] next [fst kept,a])
                open pass []
                pure (el,a)
              Fold -> pure (el,out)
              Map -> pure (out,a)
      (el,a) <- foldM step (element,fst acc) stages
      -- A standalone fold does not mutate its input. A fused pipeline
      -- compacts the final mapped values and preserves their order.
      unless (all (\(Stage op _ _) -> op == Fold) stages) $ do
        dest <- emit TAddr (OIndex base (fst kept))
        if elemTy == TInt then storeInt vec zero (fst kept) dest el
          else emitDo (OStore elemTy dest 0 el)
      kept' <- emit TInt (OKernelArith Add (fst kept) one)
      close (TBr next [kept',a])
      open next [nextKept,nextAcc]
      i' <- emit TInt (OKernelArith Add (fst i) one)
      close (TBr loop [i',fst nextKept,fst nextAcc])
      open done [resultAcc,resultKept]
      unless (all (\(Stage op _ _) -> op == Fold) stages) (emitDo (OStore TInt addr 8 (fst resultKept)))
      result <- case kernelAccumulator k of
        Nothing -> pure vec
        Just _ -> emit TVal (OMake 4 0 [fst resultAcc,vec])
      close (TRet result)
      open fallback []
      -- Preserve the whole original vector and boxed arguments until guards
      -- pass. A failed guard executes the generic passes in source order.
      let generic v (Stage op f caps) = do
            fun <- emit TVal (OFunValue f)
            closure <- foldM (\h arg -> emit TVal (OApply h [args !! arg])) fun caps
            let inputs = [closure] ++ (case (op,kernelAccumulator k) of
                  (Fold,Just (n,_)) -> [args !! n,v]
                  _ -> [v])
            emit TVal (OCall (stageFallback op) inputs)
      foldM generic vec stages >>= close . TRet
    -- the SIMD pair loop ahead of the scalar loop: two lanes a step while two
    -- remain, each step charged both elements' entry ticks (two
    -- per pair); the scalar loop takes the tail from where the pairs stopped:
    -- fewer than two left, or a pair with a result that is not a small Int
    simdPrefix args base count zero acc0 (expr,ticks) = do
      caps <- forM (take (length (kernelCaptures k)) args) $ \a ->
        if kernelElement k == KI then emit TInt (OUntag a) else pure a
      pairLoop <- freshB; pairBody <- freshB; after <- freshB
      i2 <- freshParam TInt
      close (TBr pairLoop [zero])
      open pairLoop [i2]
      remaining <- emit TInt (OKernelArith Sub count (fst i2))
      two <- constant 2
      enough <- emit TPred (OCmp Ge remaining two)
      close (TCondBr enough pairBody [] after [])
      open pairBody []
      when (polFuel policy) (emitDo (OSafepointN (2*(ticks+1))))
      cursor <- emit TAddr (OIndex base (fst i2))
      if kernelElement k == KI
        then do
          fits <- emit TPred (OSimdPair True expr caps cursor)
          pairDone <- freshB
          close (TCondBr fits pairDone [] after [])
          open pairDone []
        else emitDo (OSimdPair False expr caps cursor)
      i2' <- emit TInt (OKernelArith Add (fst i2) two)
      close (TBr pairLoop [i2'])
      open after []
      pure (fst i2, acc0)
    -- the RISC-V V strip loop for an Int sum: up to 64 lanes a strip, the
    -- lanes loaded and bound-checked (rvvLaneBound) and the accumulator kept
    -- away from the Int limits (rvvAccBound), so no prefix of the strip can
    -- overflow and the reduction is exactly the scalar fold; any strip that
    -- fails a bound hands the REST of the vector to the scalar loop, whose
    -- checked adds trap in source order
    rvvPrefix base count zero acc0 = do
      vl0 <- emit TInt ORvvVlMax
      cap <- constant 64
      useVl <- freshB; useCap <- freshB; haveMax <- freshB
      vmax <- freshParam TInt
      capLt <- emit TPred (OCmp Lt vl0 cap)
      close (TCondBr capLt useVl [] useCap [])
      open useVl []; close (TBr haveMax [vl0])
      open useCap []; close (TBr haveMax [cap])
      open haveMax [vmax]
      stripLoop <- freshB; stripBody <- freshB; pickRem <- freshB; pickMax <- freshB; picked <- freshB
      c1 <- freshB; c2 <- freshB; fast <- freshB; after <- freshB
      i3 <- freshParam TInt; acc3 <- freshParam TVal; n <- freshParam TInt; iOut <- freshParam TInt; accOut <- freshParam TVal
      close (TBr stripLoop [zero,acc0])
      open stripLoop [i3,acc3]
      remaining <- emit TInt (OKernelArith Sub count (fst i3))
      more <- emit TPred (OCmp Gt remaining zero)
      close (TCondBr more stripBody [] after [fst i3,fst acc3])
      open stripBody []
      mapM_ emitDo (fuelTick policy)
      small <- emit TPred (OCmp Lt remaining (fst vmax))
      close (TCondBr small pickRem [] pickMax [])
      open pickRem []; close (TBr picked [remaining])
      open pickMax []; close (TBr picked [fst vmax])
      open picked [n]
      cursor <- emit TAddr (OIndex base (fst i3))
      ok <- emit TPred (ORvvLanes cursor (fst n))
      rawAcc <- emit TInt (OUntag (fst acc3))
      hi <- constant (rvvAccBound (policyWidth policy)); lo <- constant (negate (rvvAccBound (policyWidth policy)))
      below <- emit TPred (OCmp Lt rawAcc hi)
      above <- emit TPred (OCmp Gt rawAcc lo)
      close (TCondBr ok c1 [] after [fst i3,fst acc3])
      open c1 []
      close (TCondBr below c2 [] after [fst i3,fst acc3])
      open c2 []
      close (TCondBr above fast [] after [fst i3,fst acc3])
      open fast []
      total <- emit TInt (ORvvSumLoaded rawAcc)
      tagged <- emit TVal (OTag total)
      i3' <- emit TInt (OKernelArith Add (fst i3) (fst n))
      close (TBr stripLoop [i3',tagged])
      open after [iOut,accOut]
      pure (fst iOut, fst accOut)


lowerRecordKernel :: Policy -> Program -> RecordKernel -> Either String Fn
lowerRecordKernel policy callbacks k = summaryFn <$> recordKernelSummary policy (M.map summarize callbacks) k

recordKernelSummary :: Policy -> M.Map Name Summary -> RecordKernel -> Either String Summary
recordKernelSummary policy callbacks k = checkRecordKernel policy callbacks k >>= lowerCheckedRecord

lowerCheckedRecord :: CheckedRecord -> Either String Summary
lowerCheckedRecord plan = finishKernel policy InlineCallbacks callbacks (recordSymbol k) argc build
  where
    (policy,callbacks,k) = recordInput plan
    argc = case operation of RecordMap {} -> 2; _ -> length (recordCaptures k) + length accumulatorKinds + 1
    columns = recordColumns k
    operation = recordOperation k
    -- The descriptor guarantees at least the highest predicate column. Cache
    -- a bounded prefix of those bases once, even when the predicate reads a
    -- sparse subset. Wider/unknown columns retain the dynamic fuel loop.
    cachedColumnCount = case operation of
      RecordFilter _ -> min 16 (1 + maximum (map fst columns))
      _ -> 0
    baseIndices = M.keys (M.fromList [(n,()) | n <- map fst columns ++ [0..cachedColumnCount-1]])
    accumulatorKinds = case operation of RecordFold _ ty -> [ty]; _ -> []
    w = if policyWidth policy == W32 then 4 else 8
    indexed a i = emit TAddr (OIndex a i)
    at a n = constant (fromIntegral n) >>= indexed a
    guardKind fallback a ty = case ty of
      KI -> emit TPred (OIsInt a) >>= assertGuard fallback
      KB -> do
        yes <- freshB; other <- freshB
        p <- emit TPred (OTagTest 1 0 a)
        close (TCondBr p yes [] other [])
        open other []
        emit TPred (OTagTest 1 1 a) >>= assertGuard fallback
        close (TBr yes []); open yes []
      _ -> pure ()
    equal fallback a n = do
      b <- constant (fromIntegral n)
      emit TPred (OCmp Eq a b) >>= assertGuard fallback
    baseAt cols idx = do
      slot <- indexed cols idx
      col <- load TAddr slot 0
      load TAddr col w
    readColumn bases i (n,ty) = do
      cursor <- indexed (bases M.! n) i
      if ty == KI then load TInt cursor 0 >>= emit TVal . OTag
                  else load TVal cursor 0
    build args = do
      fallback <- freshB
      let vec = last args
          capCount = length (recordCaptures k)
      forM_ (zip args (recordCaptures k ++ accumulatorKinds)) $ \(a,ty) -> guardKind fallback a ty
      emit TPred (OTagTest vectorTypeId 3 vec) >>= assertGuard fallback
      addr <- emit TAddr (OAddress vec)
      let (tid,var) = recordShape k
      when (tid >= 0) $ do
        load TInt addr (8+w) >>= \v -> equal fallback v tid
        load TInt addr (8+2*w) >>= \v -> equal fallback v var
      ncols <- load TInt addr (columnCountOffset w)
      required <- constant (fromIntegral (maximum (map fst columns)+1))
      emit TPred (OCmp Ge ncols required) >>= assertGuard fallback
      kinds <- load TAddr addr (kindsOffset w)
      forM_ columns $ \(n,ty) -> do
        -- Byte offsets are bounded in the IR; indexing keeps wide records
        -- independent of target load-immediate limits.
        ptr <- at kinds (n `div` w)
        kind <- emit TInt (OLoadByte ptr (n `mod` w))
        equal fallback kind (kindByteOf ty)
      count <- load TInt addr 8
      zero <- constant 0; one <- constant 1
      acc0 <- case operation of RecordFold _ _ -> pure (args !! capCount); _ -> emit TVal (ONullary 0 0)
      setup <- freshB; loop <- freshB; body <- freshB; done <- freshB; next <- freshB
      resultAcc <- freshParam TVal; resultKept <- freshParam TInt
      empty <- emit TPred (OCmp Eq count zero)
      close (TCondBr empty done [acc0,zero] setup [])
      open setup []
      cols <- load TAddr addr (columnsOffset w)
      bases <- M.fromList <$> forM baseIndices (\n -> do idx <- constant (fromIntegral n); b <- baseAt cols idx; pure (n,b))
      i <- freshParam TInt; kept <- freshParam TInt; acc <- freshParam TVal
      -- the GPU hook answers a tagged Int when it took the fold, 0 when it declined
      when (recordGpuPairSum k) $ do
        seed <- emit TInt (OUntag acc0)
        answer <- emit TVal (OCall (Callee "fpr_gpu_vec_fold_pair_sum_tagged" (Foreign "fpr_gpu_vec_fold_pair_sum_tagged") [TAddr,TAddr,TInt,TInt] TVal)
                                [bases M.! 0, bases M.! 1, count, seed])
        taken <- emit TPred (OIsInt answer)
        cpu <- freshB
        close (TCondBr taken done [answer,zero] cpu [])
        open cpu []
      close (TBr loop [zero,zero,acc0])
      open loop [i,kept,acc]
      more <- emit TPred (OCmp Lt (fst i) count)
      close (TCondBr more body [] done [fst acc,fst kept])
      open body []
      mapM_ emitDo (fuelTick policy)
      values <- M.fromList <$> forM columns (\col@(n,_) -> do v <- readColumn bases (fst i) col; pure (n,v))
      nextKept <- freshParam TInt; nextAcc <- freshParam TVal
      case operation of
        RecordFold f _ -> do
          a <- callback f (take capCount args ++ [fst acc] ++ map ((values M.!) . fst) columns)
          close (TBr next [fst kept,a])
        RecordMap bindings fields -> do
          -- All row expressions see the original values until the first store.
          let run temps (RowCall name inputs) = do
                vs <- forM inputs $ \arg -> case arg of
                  CaptureField n -> emit TVal (OField n (head args))
                  RowColumn n -> pure (values M.! n)
                  RowTemp n -> pure (temps M.! n)
                callback name vs
          temps <- foldM (\env (i,entry) -> do
            v <- run env entry
            pure (M.insert i v env)) M.empty (zip [0..] bindings)
          outputs <- mapM (run temps) fields
          forM_ (zip columns outputs) $ \((n,ty),out) -> do
            dest <- indexed (bases M.! n) (fst i)
            if ty == KI
              then constant (fromIntegral n) >>= \column -> storeInt vec column (fst i) dest out
              else emitDo (OStore TVal dest 0 out)
          close (TBr next [fst kept,fst acc])
        RecordFilter f -> do
          out <- callback f (map ((values M.!) . fst) columns)
          keep <- emit TPred (OTruth out)
          copy <- freshB; copyPrefix <- freshB; copyLoop <- freshB; copyBody <- freshB; copied <- freshB
          close (TCondBr keep copy [] next [fst kept,fst acc])
          open copy []
          same <- emit TPred (OCmp Eq (fst i) (fst kept))
          close (TCondBr same copied [] copyPrefix [])
          open copyPrefix []
          -- Copy all cached columns, including fields unused by the predicate.
          -- Pay this bounded strip's column ticks before its ordered stores.
          -- No callback or checked arithmetic occurs inside the strip; the
          -- fixed cap keeps its selected segment finite. Unknown tail columns
          -- still yield individually in the dynamic loop below.
          when (polFuel policy) (emitDo (OSafepointN cachedColumnCount))
          forM_ [0..cachedColumnCount-1] $ \n -> do
            src <- indexed (bases M.! n) (fst i)
            dst <- indexed (bases M.! n) (fst kept)
            word <- load TVal src 0
            emitDo (OStore TVal dst 0 word)
          firstDynamic <- constant (fromIntegral cachedColumnCount)
          close (TBr copyLoop [firstDynamic])
          j <- freshParam TInt
          open copyLoop [j]
          moreCols <- emit TPred (OCmp Lt (fst j) ncols)
          close (TCondBr moreCols copyBody [] copied [])
          open copyBody []
          -- The width is dynamic, so keep this inner loop fuel-bounded too.
          mapM_ emitDo (fuelTick policy)
          base <- baseAt cols (fst j)
          src <- indexed base (fst i); dst <- indexed base (fst kept)
          word <- load TVal src 0
          emitDo (OStore TVal dst 0 word)
          j' <- emit TInt (OKernelArith Add (fst j) one)
          close (TBr copyLoop [j'])
          open copied []
          kept' <- emit TInt (OKernelArith Add (fst kept) one)
          close (TBr next [kept',fst acc])
      open next [nextKept,nextAcc]
      i' <- emit TInt (OKernelArith Add (fst i) one)
      close (TBr loop [i',fst nextKept,fst nextAcc])
      open done [resultAcc,resultKept]
      result <- case operation of
        RecordFold _ _ -> emit TVal (OMake 4 0 [fst resultAcc,vec])
        RecordFilter _ -> emitDo (OStore TInt addr 8 (fst resultKept)) >> pure vec
        RecordMap {} -> pure vec
      close (TRet result)
      open fallback []
      fun <- emit TVal (OFunValue (recordOriginal k))
      let caps = case operation of RecordMap {} -> [args !! 0 | recordHasCapture k]; _ -> take capCount args
      closure <- foldM (\h a -> emit TVal (OApply h [a])) fun caps
      let (op,inputs) = case operation of
            RecordFold _ _ -> (Fold,[closure,args !! capCount,vec])
            RecordFilter _ -> (Filter,[closure,vec])
            RecordMap {} -> (Map,[closure,vec])
      emit TVal (OCall (stageFallback op) inputs) >>= close . TRet


-- Vector.mapAs layout f v: a layout-changing map. The output vector is built
-- by the runtime (Vector.new or Vector.newAs layout, then one push per element),
-- the callback is the ORDINARY tagged function (its own messages, its own
-- fuel tick), and the input is freed at the end. Int, boxed and float inputs are read as
-- one word; an Int word is tagged on the way in. No callback is cloned.
lowerMapAsKernel :: Policy -> MapAsKernel -> Either String Fn
lowerMapAsKernel policy k = summaryFn <$> mapAsKernelSummary policy k

mapAsKernelSummary :: Policy -> MapAsKernel -> Either String Summary
mapAsKernelSummary policy k = checkMapAsKernel policy k >>= lowerCheckedMapAs

lowerCheckedMapAs :: CheckedMapAs -> Either String Summary
lowerCheckedMapAs plan = do
  empty <- checkSummaries (policyWidth policy) M.empty
  finishKernel policy CallCallbacks empty (mapAsSymbol k) (mapAsCaptures k + 1) build
  where
    (policy,k) = mapAsInput plan
    w = if policyWidth policy == W32 then 4 else 8
    build args = do
      fallback <- freshB
      let caps = init args; vec = last args
      -- an Int (1), boxed (2) or float (4) column; a record vector goes generic
      isInt <- emit TPred (OTagTest vectorTypeId 1 vec)
      ready <- freshB; boxedTest <- freshB; floatTest <- freshB
      close (TCondBr isInt ready [] boxedTest [])
      open boxedTest []
      isBoxed <- emit TPred (OTagTest vectorTypeId 2 vec)
      close (TCondBr isBoxed ready [] floatTest [])
      open floatTest []
      emit TPred (OTagTest vectorTypeId 4 vec) >>= assertGuard fallback
      close (TBr ready [])
      open ready []
      addr <- emit TAddr (OAddress vec)
      count <- load TInt addr 8
      out0 <- if null (mapAsLayout k)
        then do unit <- emit TVal (ONullary 0 0); emit TVal (OCall (halCallee "Vector.Lin.new" 1) [unit])
        else do spec <- emit TVal (OString (mapAsLayout k)); emit TVal (OCall (halCallee "Vector.Lin.newAs" 1) [spec])
      zero <- constant 0; one <- constant 1
      setup <- freshB; loop <- freshB; body <- freshB; done <- freshB
      tagIt <- freshB; rawIt <- freshB; joined <- freshB
      resultOut <- freshParam TVal
      empty <- emit TPred (OCmp Eq count zero)
      close (TCondBr empty done [out0] setup [])
      open setup []
      cols <- load TAddr addr (columnsOffset w)
      col0 <- load TAddr cols 0
      base <- load TAddr col0 w
      i <- freshParam TInt; out <- freshParam TVal
      close (TBr loop [zero,out0])
      open loop [i,out]
      more <- emit TPred (OCmp Lt (fst i) count)
      close (TCondBr more body [] done [fst out])
      open body []
      mapM_ emitDo (fuelTick policy)
      cursor <- emit TAddr (OIndex base (fst i))
      close (TCondBr isInt tagIt [] rawIt [])
      open tagIt []
      raw <- load TInt cursor 0
      tagged <- emit TVal (OTag raw)
      close (TBr joined [tagged])
      open rawIt []
      word <- load TVal cursor 0
      close (TBr joined [word])
      element <- freshParam TVal
      open joined [element]
      mapped <- emit TVal (OCall (Callee (mapAsOriginal k) Local (replicate (length args) TVal) TVal) (caps ++ [fst element]))
      out' <- emit TVal (OCall (halCallee "Vector.Lin.push" 2) [mapped,fst out])
      i' <- emit TInt (OKernelArith Add (fst i) one)
      close (TBr loop [i',out'])
      open done [resultOut]
      _ <- emit TVal (OCall (halCallee "Vector.Lin.free" 1) [vec])
      close (TRet (fst resultOut))
      open fallback []
      fun <- emit TVal (OFunValue (mapAsOriginal k))
      closure <- foldM (\h a -> emit TVal (OApply h [a])) fun caps
      spec <- emit TVal (OString (mapAsLayout k))
      emit TVal (OCall (halCallee "Vector.Lin.mapAs" 3) [spec,closure,vec]) >>= close . TRet
