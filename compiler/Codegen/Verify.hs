{-# LANGUAGE LambdaCase #-}
-- Codegen.Verify: the mandatory checks on a typed-IR function.
--
-- A function that fails here is a compiler error, never a fallback
-- (docs/2026-10-20-TYPED-NATIVE-IR-PLAN.md, "Selection, fallback and
-- cache policy").  The checks: block identities, single definitions,
-- operation signatures and result types, terminators and their edges,
-- block-argument counts and types, reachability, and dominance of every
-- use by its definition.
module Codegen.Verify (verifyFn, verifyFnWith, verifyFnProfile, verifyFnProfileWith, verifyProgram, verifyProgramProfile, verifyProgramWidth, verifySummariesWidth, VerifiedProgram, verifiedSummaries, checkSummaries, recheckSummaries, opSignature, opSignatureProfile, solJitTyOk, simdExprOk) where

import Codegen.IR
import Codegen.ControlFlow (reachable,dominators)
import Codegen.Summary (Summary, summarize, summaryFn, summaryFlow, summaryBlocks, summaryEntrySignature, definitionBlocks, valueTypes)
import Control.Monad (forM_, unless, when)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- Types admitted in the SolJitIR profile.
solJitTyOk :: Ty -> Bool
solJitTyOk = \case
  TRaw W64 -> True
  TF64 -> True
  TAddr -> True
  TPred -> True
  _ -> False

-- the operand types an operation needs and the type it produces (NativeIR default)
opSignature :: (VId -> Either String Ty) -> Op -> Either String (Maybe Ty)
opSignature = opSignatureProfile NativeIR

opSignatureProfile :: IRProfile -> (VId -> Either String Ty) -> Op -> Either String (Maybe Ty)
opSignatureProfile SolJitIR tyOf = \case
  OConstRaw64 _ -> pure (Just (TRaw W64))
  OConstF64 _ -> pure (Just TF64)
  OSolArith _ a b -> expect a (TRaw W64) >> expect b (TRaw W64) >> pure (Just (TRaw W64))
  OSolArithU _ a b -> expect a (TRaw W64) >> expect b (TRaw W64) >> pure (Just (TRaw W64))
  ORawCmp _ a b -> expect a (TRaw W64) >> expect b (TRaw W64) >> pure (Just TPred)
  OF64Bin FSqrt _ _ -> Left "SolJitIR uses OF64Unary FUSqrt for square root"
  OF64Bin _ a b -> expect a TF64 >> expect b TF64 >> pure (Just TF64)
  OF64Unary _ a -> expect a TF64 >> pure (Just TF64)
  OF64Cmp _ a b -> expect a TF64 >> expect b TF64 >> pure (Just TPred)
  OF64FromRaw64 a -> expect a (TRaw W64) >> pure (Just TF64)
  ORaw64FromF64 a -> expect a TF64 >> pure (Just (TRaw W64))
  ORaw64OfPred a -> expect a TPred >> pure (Just (TRaw W64))
  OPredOfRaw64 a -> expect a (TRaw W64) >> pure (Just TPred)
  OLoadIdx t base idx -> do
    unless (t `elem` [TRaw W64, TF64, TAddr]) (Left ("SolJitIR load does not support type " ++ show t))
    expect base TAddr >> expect idx (TRaw W64) >> pure (Just t)
  OStoreIdx t base idx val -> do
    unless (t `elem` [TRaw W64, TF64, TAddr]) (Left ("SolJitIR store does not support type " ++ show t))
    expect base TAddr >> expect idx (TRaw W64) >> expect val t >> pure Nothing
  OSolFuelTick -> pure Nothing
  OSolTrap -> pure Nothing
  ONot v -> expect v TPred >> pure (Just TPred)
  OCall c as -> do
    unless (calleeKind c == Local) (Left ("SolJitIR call " ++ calleeName c ++ " must be Local"))
    when (length as /= length (calleeParams c)) $
      Left ("call " ++ calleeName c ++ ": " ++ show (length as) ++ " arguments for " ++ show (length (calleeParams c)) ++ " parameters")
    when (length as > arityCeiling) $ Left ("call " ++ calleeName c ++ ": " ++ show (length as) ++ " arguments is above the ceiling of " ++ show arityCeiling)
    unless (all solJitTyOk (calleeParams c) && solJitTyOk (calleeResult c))
      (Left ("SolJitIR call " ++ calleeName c ++ " uses a non-SolJitIR type"))
    mapM_ (uncurry expect) (zip as (calleeParams c))
    pure (Just (calleeResult c))
  op -> Left ("NativeIR operation " ++ show op ++ " is not allowed in SolJitIR profile")
  where
    expect v t = do
      t' <- tyOf v
      unless (t' == t) (Left (show v ++ " is " ++ show t' ++ ", " ++ show t ++ " needed"))
opSignatureProfile NativeIR tyOf = \case
  OConstInt n -> do
    unless (intFits64 n) (Left ("const " ++ show n ++ " is outside the Int range"))
    pure (Just TInt)
  ONullary _ _ -> pure (Just TVal)
  OString _ -> pure (Just TVal)
  -- a big integer is never in the small range (bigint.inc normalises)
  OBigInt n -> if intFitsWidth W32 n then Left ("a big-integer constant inside the small range: " ++ show n) else pure (Just TVal)
  OBoxedFloat width bits -> do
    unless (bits >= 0 && bits < 2 ^ widthBits width) (Left "a boxed float has out-of-range IEEE bits")
    pure (Just TVal)
  OMake tid variant fields -> do
    when (tid < 0 || variant < 0 || toInteger tid > 2147483647 || toInteger variant > 2147483647) (Left "constructor header is outside signed 32-bit layout")
    when (null fields) (Left "an empty constructor uses nullary")
    mapM_ (`expect` TVal) fields
    pure (Just TVal)
  OReuse tid variant root fields -> do
    when (tid < 0 || variant < 0) (Left "constructor header is outside signed 32-bit layout")
    when (null fields) (Left "a reuse of a nullary constructor")
    expect root TVal
    mapM_ (`expect` TVal) fields
    pure (Just TVal)
  OAddress v -> expect v TVal >> pure (Just TAddr)
  OVectorView part v -> expect v TVal >> pure (Just (if part == ViewBase then TAddr else TInt))
  OIndex a i -> expect a TAddr >> expect i TInt >> pure (Just TAddr)
  OIndexByte a i -> expect a TAddr >> expect i TInt >> pure (Just TAddr)
  OLoad t a n -> memory t a n >> pure (Just t)
  OLoadByte a n -> memory TInt a n >> pure (Just TInt)
  OStore t a n v -> memory t a n >> expect v t >> pure Nothing
  OSetField index obj val -> do
    when (index < 0 || toInteger index > 268435454) (Left "field index is outside the native displacement range")
    expect obj TVal
    expect val TVal
    pure Nothing
  OField index obj -> do
    when (index < 0 || toInteger index > 268435454) (Left "field index is outside the native displacement range")
    expect obj TVal
    pure (Just TVal)
  OStrLen str -> expect str TVal >> pure (Just TInt)
  ORegionRoom m -> expect m TVal >> pure (Just TPred)
  OHartCell j -> do
    when (j < 0 || j > 63) (Left "hart cell outside the hart block's addressed words")
    pure (Just TInt)
  OCharAt str index -> expect str TVal >> expect index TInt >> pure (Just TInt)
  OTag v -> expect v TInt >> pure (Just TVal)
  OUntag v -> expect v TVal >> pure (Just TInt)
  OWordOfInt v -> expect v TInt >> pure (Just TVal)
  OIntOfWord lo hi v -> do
    unless (lo <= hi && intFits64 lo && intFits64 hi) (Left ("a field's range " ++ show lo ++ ".." ++ show hi ++ " is no range of small Ints"))
    expect v TVal
    pure (Just TInt)
  OBoolOf v -> expect v TPred >> pure (Just TVal)
  OTruth v -> expect v TVal >> pure (Just TPred)
  ONot v -> expect v TPred >> pure (Just TPred)
  OIsInt v -> expect v TVal >> pure (Just TPred)
  OTagTest _ _ v -> expect v TVal >> pure (Just TPred)
  OVariantTest t c v -> do
    when (c < 0 || toInteger c > 2147483647) (Left "constructor variant is outside signed 32-bit layout")
    when (t < 0 || toInteger t > 2147483647) (Left "typeid is outside signed 32-bit layout")
    expect v TVal
    pure (Just TPred)
  OVariantOf t v -> do
    when (t < 0 || toInteger t > 2147483647) (Left "typeid is outside signed 32-bit layout")
    expect v TVal
    pure (Just TInt)
  OSymbol sym -> do
    when (null sym) (Left "an empty symbol")
    pure (Just TVal)
  OFunValue n -> do
    when (null n) (Left "a function value without a name")
    pure (Just TVal)
  OApply f as -> do
    expect f TVal
    mapM_ (`expect` TVal) as
    when (null as) (Left "an application without arguments")
    pure (Just TVal)
  OKernelArith _ a b -> expect a TInt >> expect b TInt >> pure (Just TInt)
  OArith _ a b -> expect a TInt >> expect b TInt >> pure (Just TInt)
  OArithVal _ a b -> expect a TVal >> expect b TVal >> pure (Just TVal)
  OArithU _ a b -> expect a TInt >> expect b TInt >> pure (Just TInt)
  OSmallWord v -> expect v TInt >> pure (Just TPred)
  OArithFits _ a b -> expect a TInt >> expect b TInt >> pure (Just TPred)
  OBit _ a b -> expect a TInt >> expect b TInt >> pure (Just TInt)
  OShlImm a k -> if k < 1 || k > 62 then Left ("shl by " ++ show k ++ " is outside 1..62") else expect a TInt >> pure (Just TInt)
  OSarImm a k -> if k < 0 || k > 63 then Left ("sar by " ++ show k ++ " is outside 0..63") else expect a TInt >> pure (Just TInt)
  OBitVal _ a b -> expect a TVal >> expect b TVal >> pure (Just TVal)
  OShift _ a b -> expect a TInt >> expect b TInt >> pure (Just TInt)
  OCmp _ a b -> expect a TInt >> expect b TInt >> pure (Just TPred)
  OCmpVal _ a b -> expect a TVal >> expect b TVal >> pure (Just TPred)
  OEqVal _ a b -> expect a TVal >> expect b TVal >> pure (Just TPred)
  OBits n -> do
    unless (n >= negate (2 ^ (63 :: Int)) && n < 2 ^ (63 :: Int)) (Left ("bits " ++ show n ++ " is not a signed 64-bit word"))
    pure (Just TVal)
  OFloatBin _ a b -> expect a TVal >> expect b TVal >> pure (Just TVal)
  OI64Arith Div _ _ -> Left "I64 division is the C entry's (its zero and overflow rules), never OI64Arith"
  OI64Arith _ a b -> expect a TVal >> expect b TVal >> pure (Just TVal)
  OI64Bit _ a b -> expect a TVal >> expect b TVal >> pure (Just TVal)
  OI64Cmp _ a b -> expect a TVal >> expect b TVal >> pure (Just TPred)
  OFloatOfInt a -> expect a TInt >> pure (Just TVal)
  OFloatCmp _ a b -> expect a TVal >> expect b TVal >> pure (Just TPred)
  OFloatTree t -> do
    case t of FNode {} -> pure (); FLeaf _ -> Left "a float tree is at least one operation"
    unless (ftreeRegisters t <= ftreeScratch) (Left ("a float tree needs " ++ show (ftreeRegisters t) ++ " scratch registers, " ++ show ftreeScratch ++ " exist"))
    mapM_ (`expect` TVal) (ftreeLeaves t)
    pure (Just TVal)
  OFloat32Tree t -> do
    case t of FNode {} -> pure (); FLeaf _ -> Left "a float tree is at least one operation"
    unless (ftreeRegisters t <= ftreeScratch) (Left ("a float tree needs " ++ show (ftreeRegisters t) ++ " scratch registers, " ++ show ftreeScratch ++ " exist"))
    mapM_ (`expect` TVal) (ftreeLeaves t)
    pure (Just TVal)
  OFloatCmpTree _ a b -> checkTrees a b
  OFloat32CmpTree _ a b -> checkTrees a b
  OFloat32Bin _ a b -> expect a TVal >> expect b TVal >> pure (Just TVal)
  OFloat32Cmp _ a b -> expect a TVal >> expect b TVal >> pure (Just TPred)
  OCall c as -> do
    when (length as /= length (calleeParams c)) $
      Left ("call " ++ calleeName c ++ ": " ++ show (length as) ++ " arguments for " ++ show (length (calleeParams c)) ++ " parameters")
    when (length as > arityCeiling) $ Left ("call " ++ calleeName c ++ ": " ++ show (length as) ++ " arguments is above the ceiling of " ++ show arityCeiling)
    mapM_ (uncurry expect) (zip as (calleeParams c))
    when (case calleeResult c of TProduct _ -> True; _ -> False) (Left ("call " ++ calleeName c ++ ": a product answer needs a product call"))
    pure (Just (calleeResult c))
  OCallProduct c as -> do
    when (isForeign c) (Left "product call: foreign entries require a tagged adapter")
    when (length as /= length (calleeParams c)) $
      Left ("call " ++ calleeName c ++ ": " ++ show (length as) ++ " arguments for " ++ show (length (calleeParams c)) ++ " parameters")
    when (length as > arityCeiling) $ Left ("call " ++ calleeName c ++ ": " ++ show (length as) ++ " arguments is above the ceiling of " ++ show arityCeiling)
    mapM_ (uncurry expect) (zip as (calleeParams c))
    unless (case calleeResult c of TProduct _ -> True; _ -> False) (Left ("product call " ++ calleeName c ++ " answers " ++ show (calleeResult c)))
    pure (Just TVal)
  OResult i -> do
    unless (i >= 1 && i < 8) (Left "product result index outside supported range")
    pure (Just TVal)
  OSafepoint -> pure Nothing
  OSafepointN n -> do
    unless (n >= 1) (Left "a counted safepoint charges at least one tick")
    pure Nothing
  OSimdPair int e caps a -> do
    expect a TAddr
    mapM_ (`expect` (if int then TInt else TVal)) caps
    unless (all (\n -> n >= 0 && n < length caps) (simdCaptures e)) (Left "SIMD capture index outside its operand list")
    simdExprOk int e
    pure (if int then Just TPred else Nothing)
  ORvvVlMax -> pure (Just TInt)
  ORvvLanes a n -> expect a TAddr >> expect n TInt >> pure (Just TPred)
  ORvvSumLoaded acc -> expect acc TInt >> pure (Just TInt)
  OStackCheck -> pure Nothing
  op | isSolJitOp op -> Left ("SolJitIR operation " ++ show op ++ " is not allowed in NativeIR profile")
  where
    checkTrees a b = do
      let budget = max (ftreeRegisters a) (1 + ftreeRegisters b)
      unless (budget <= ftreeScratch) (Left "a comparison tree exceeds the scratch register budget")
      mapM_ (`expect` TVal) (ftreeLeaves a ++ ftreeLeaves b)
      pure (Just TPred)
    memory t a n = do
      unless (t `elem` [TInt,TVal,TAddr]) (Left "unsupported memory representation")
      unless (n >= 0 && n <= 255) (Left "memory offset outside portable displacement range")
      expect a TAddr
    expect v t = do
      t' <- tyOf v
      unless (t' == t) (Left (show v ++ " is " ++ show t' ++ ", " ++ show t ++ " needed"))

verifyFn :: Program -> Fn -> Either String ()
verifyFn = verifyFnProfile NativeIR

verifyFnProfile :: IRProfile -> Program -> Fn -> Either String ()
verifyFnProfile profile program = verifyFnProfileWith profile program . summarize

-- with the function's shared facts (Codegen.Summary)
verifyFnWith :: Program -> Summary -> Either String ()
verifyFnWith = verifyFnProfileWith NativeIR

verifyFnProfileWith :: IRProfile -> Program -> Summary -> Either String ()
verifyFnProfileWith profile = verifyWithEntriesProfile profile . M.mapMaybe entrySignature

verifyWithEntries :: Entries -> Summary -> Either String ()
verifyWithEntries = verifyWithEntriesProfile NativeIR

verifyWithEntriesProfile :: IRProfile -> Entries -> Summary -> Either String ()
verifyWithEntriesProfile profile entries summary = let fn = summaryFn summary in mapLeft (("verify " ++ fnName fn ++ ": ") ++) $ do
  let blocks = fnBlocks fn
      ids = map bId blocks
  when (null blocks) (Left "no blocks")
  case profile of
    SolJitIR -> unless (solJitTyOk (fnResult fn)) (Left ("SolJitIR result type not allowed: " ++ show (fnResult fn)))
    NativeIR -> case fnResult fn of
      TProduct n -> unless (n >= 2 && n <= 8) (Left "unsupported product result width")
      _ -> pure ()
  when (length (S.fromList ids) /= length ids) (Left "duplicate block id")
  let byId = summaryBlocks summary
  entry <- maybe (Left "entry block missing") Right (M.lookup (fnEntry fn) byId)
  when (length (bParams entry) > arityCeiling) (Left ("arity " ++ show (length (bParams entry)) ++ " is above the ceiling of " ++ show arityCeiling))
  -- single definitions, and the type of every value
  let defs = concatMap blockDefs blocks
      defIds = map fst defs
  when (length (S.fromList defIds) /= length defIds) (Left "a value is defined twice")
  when (any (\(VId i) -> i < 0) defIds) (Left "negative SSA identity is reserved")
  when (any (\(_, t) -> case t of TProduct _ -> True; _ -> False) defs)
    (Left "product result type cannot be an SSA operand")
  when (profile == SolJitIR) $
    forM_ defs $ \(v, t) -> unless (solJitTyOk t) (Left ("SolJitIR value " ++ show v ++ " has disallowed type " ++ show t))
  let tyMap = valueTypes summary
      tyOf v = maybe (Left (show v ++ " is never defined")) Right (M.lookup v tyMap)
  -- operation signatures and declared result types
  forM_ blocks $ \b -> forM_ (bInstrs b) $ \(Instr d op) -> do
    r <- mapLeft ((show (bId b) ++ ": ") ++) (opSignatureProfile profile tyOf op)
    case (d, r) of
      (Nothing, Nothing) -> pure ()
      (Just (v, t), Just t') -> unless (t == t') (Left (show (bId b) ++ ": " ++ show v ++ " declared " ++ show t ++ ", operation gives " ++ show t'))
      (Nothing, Just _) -> Left (show (bId b) ++ ": a result is discarded")
      (Just (v, _), Nothing) -> Left (show (bId b) ++ ": " ++ show v ++ " defined by an operation without a result")
  -- terminators: targets, argument counts and types
  forM_ blocks $ \b -> do
    let here = show (bId b) ++ ": "
    case bTerm b of
      TRet v -> do
        t <- tyOf v
        unless (t == fnResult fn) (Left (here ++ "returns " ++ show t ++ ", " ++ show (fnResult fn) ++ " needed"))
      TRetProduct vs -> do
        when (profile == SolJitIR) (Left (here ++ "TRetProduct is not allowed in SolJitIR profile"))
        unless (length vs >= 2 && length vs <= 8 && fnResult fn == TProduct (length vs)) (Left (here ++ "returns a product from a function answering " ++ show (fnResult fn)))
        forM_ vs $ \v -> tyOf v >>= \t -> unless (t == TVal) (Left (here ++ "returns " ++ show v ++ " as " ++ show t ++ " in a product"))
      TCondBr c _ _ _ _ -> do
        t <- tyOf c
        unless (t == TPred) (Left (here ++ "branches on " ++ show t ++ ", TPred needed"))
      TTailCall c as -> do
        when (profile == SolJitIR && calleeKind c /= Local)
          (Left (here ++ "SolJitIR tail call " ++ calleeName c ++ " must be Local"))
        when (isForeign c && case calleeResult c of TProduct _ -> True; _ -> False)
          (Left "product tail call: foreign entries require a tagged adapter")
        when (length as /= length (calleeParams c)) (Left (here ++ "tail call " ++ calleeName c ++ ": wrong arity"))
        when (length as > arityCeiling) (Left (here ++ "tail call " ++ calleeName c ++ ": " ++ show (length as) ++ " arguments is above the ceiling of " ++ show arityCeiling))
        when (calleeResult c /= fnResult fn) (Left (here ++ "tail call " ++ calleeName c ++ " answers " ++ show (calleeResult c) ++ ", this function " ++ show (fnResult fn)))
        forM_ (zip as (calleeParams c)) $ \(a, t) -> do
          t' <- tyOf a
          unless (t' == t) (Left (here ++ "tail call argument " ++ show a ++ " is " ++ show t' ++ ", " ++ show t ++ " needed"))
      TBr _ _ -> pure ()
      TUnreachable msg -> when (null msg) (Left (here ++ "an unreachable terminator without a reason"))
    forM_ (termSuccs (bTerm b)) $ \(target, args) -> do
      tb <- maybe (Left (here ++ "jump to a missing block " ++ show target)) Right (M.lookup target byId)
      when (length args /= length (bParams tb)) (Left (here ++ "jump to " ++ show target ++ " passes " ++ show (length args) ++ " arguments for " ++ show (length (bParams tb)) ++ " parameters"))
      forM_ (zip args (bParams tb)) $ \(a, (_, t)) -> do
        t' <- tyOf a
        unless (t' == t) (Left (here ++ "jump argument " ++ show a ++ " is " ++ show t' ++ ", " ++ show t ++ " needed"))
  -- Product definitions are one indivisible, ordered result packet.
  forM_ blocks $ \b -> do
    let packets [] = pure ()
        packets (Instr d (OCallProduct c _):xs) = productCallResults c d xs >>= packets . snd
        packets (Instr _ (OResult _):_) = Left (show (bId b) ++ ": product result outside its call packet")
        packets (_:xs) = packets xs
    packets (bInstrs b)
  -- reachability and dominance
  let flow = summaryFlow summary
  forM_ blocks $ \b -> unless (S.member (bId b) (reachable flow)) (Left (show (bId b) ++ " is unreachable"))
  let doms = dominators flow
      definedIn = definitionBlocks summary
      -- a use in block b is dominated when the value is a parameter of b,
      -- an earlier instruction of b, or a definition in a strict dominator
      check b seen v = case M.lookup v definedIn of
        Nothing -> Left (show (bId b) ++ ": " ++ show v ++ " is never defined")
        Just d | d == bId b -> unless (S.member v seen) (Left (show (bId b) ++ ": " ++ show v ++ " is used before its definition"))
               | otherwise -> unless (S.member d (doms M.! bId b)) (Left (show (bId b) ++ ": " ++ show v ++ " is defined in " ++ show d ++ ", which does not dominate"))
  forM_ blocks $ \b -> do
    let go seen [] = forM_ (termUses (bTerm b)) (check b seen)
        go seen (Instr d op : rest) = do
          forM_ (opUses op) (check b seen)
          go (maybe seen (\(v, _) -> S.insert v seen) d) rest
    go (S.fromList (map fst (bParams b))) (bInstrs b)
  -- a known local callee that is in the program must agree on its convention
  forM_ (concatMap blockCallees blocks) $ \c -> case M.lookup (calleeName c) entries of
      Just (ps,result) | calleeKind c == Local -> do
        unless (ps == calleeParams c) (Left ("call " ++ calleeName c ++ ": declared " ++ show (calleeParams c) ++ ", its entry takes " ++ show ps))
        unless (result == calleeResult c) (Left ("call " ++ calleeName c ++ ": declared to answer " ++ show (calleeResult c) ++ ", it answers " ++ show result))
      _ -> pure ()
  pure ()
  where
    mapLeft f = either (Left . f) Right

verifyProgram :: Program -> Either String ()
verifyProgram = verifyProgramProfile NativeIR

verifyProgramProfile :: IRProfile -> Program -> Either String ()
verifyProgramProfile profile p = mapM_ (verifyWithEntriesProfile profile (summaryEntries summaries)) (M.elems summaries)
  where summaries = M.map summarize p

-- Width is an explicit compilation policy, shared by lowering, validation,
-- evaluation and target selection. Do not admit a 63-bit constant in RV32.
verifyProgramWidth :: Width -> Program -> Either String ()
verifyProgramWidth width = verifySummariesWidth width . M.map summarize

verifySummariesWidth :: Width -> M.Map Name Summary -> Either String ()
verifySummariesWidth width summaries = () <$ checkSummaries width summaries

-- Only successful validation constructs a snapshot. Its width stays fixed
-- across edits. A changed local call interface invalidates callers too.
type Entries = M.Map Name ([Ty], Ty)

data VerifiedProgram = VerifiedProgram Width (M.Map Name Summary) Entries

verifiedSummaries :: VerifiedProgram -> M.Map Name Summary
verifiedSummaries (VerifiedProgram _ summaries _) = summaries

summaryEntries :: M.Map Name Summary -> Entries
summaryEntries = M.mapMaybe summaryEntrySignature

checkSummaries :: Width -> M.Map Name Summary -> Either String VerifiedProgram
checkSummaries width summaries = checkMembers width (summaryEntries summaries) summaries summaries

recheckSummaries :: VerifiedProgram -> M.Map Name Summary -> Either String VerifiedProgram
recheckSummaries (VerifiedProgram width previous previousEntries) current =
  checkMembers width entries current changed
  where
    entries = summaryEntries current
    entriesChanged = previousEntries /= entries
    changed = M.filterWithKey needsCheck current
    needsCheck name s = case M.lookup name previous of
      Nothing -> True
      Just old -> summaryFn old /= summaryFn s ||
        (entriesChanged && any affected (concatMap blockCallees (fnBlocks (summaryFn s))))
    affected c = calleeKind c == Local && M.lookup name previousEntries /= M.lookup name entries
      where name = calleeName c

checkMembers :: Width -> Entries -> M.Map Name Summary -> M.Map Name Summary -> Either String VerifiedProgram
checkMembers width entries whole members = do
  mapM_ (verifyWithEntries entries) (M.elems members)
  forM_ (M.elems members) $ \summary -> forM_ (fnBlocks (summaryFn summary)) $ \b ->
    forM_ (bInstrs b) $ \(Instr _ op) -> case op of
      OLoad _ _ n -> aligned n
      OStore _ _ n _ -> aligned n
      OConstInt n -> unless (intFitsWidth width n) (Left ("verify " ++ fnName (summaryFn summary) ++ ": literal exceeds " ++ show width ++ " Int range"))
      OBoxedFloat _ _ -> unless (width == W32) (Left "boxed float constants require the 32-bit word policy")
      _ -> pure ()
  pure (VerifiedProgram width whole entries)
  where
    aligned n = unless (n `mod` (widthBits width `div` 8) == 0) (Left "unaligned word memory operation")

-- A SIMD pair body: at most the 15 scratch vector registers (v17..v31); an
-- Int body is exactly one + or - over the lane, captures and literals (the stored
-- lanes' 63-bit fit is then the whole overflow test); an F64 body uses + - * only.
simdExprOk :: Bool -> SimdExpr -> Either String ()
simdExprOk int e = do
  unless (simdRegisters e <= 15) (Left "a SIMD pair expression needs more than the 15 scratch vector registers")
  if int
    then case e of
      SInt op x y | op `elem` [Add, Sub], leaf x, leaf y -> pure ()
      _ -> Left "an Int SIMD pair is exactly one + or - over the lane, captures and literals"
    else unless (floatOnly e) (Left "an F64 SIMD pair uses F64 + - * over the lane, captures and literals")
  where
    leaf = \case SLane -> True; SCapture _ -> True; SConst _ -> True; _ -> False
    floatOnly = \case SLane -> True; SCapture _ -> True; SConst _ -> True; SFloat op x y -> op `notElem` [FDiv, FSqrt] && floatOnly x && floatOnly y; SInt {} -> False
