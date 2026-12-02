{-# LANGUAGE LambdaCase #-}
-- Direct x86-64 selection from typed scalar IR. No shared-RISC assembly is
-- generated or parsed here. Selection exposes two-address ties, fixed
-- division registers, argument cells and call clobbers to shared placement.
module Codegen.Target.X64
  ( X64Config (..), X64Hart (..), x64InterfaceRev, x64SelectionRev, emitFnX64, emitFnX64WithSymbols, x64RegisterFile, allocConfig, fuelSaveWrapper, allocSaveWrapper, stackGrowWrapper, renderItem ) where

import Compiler.DataLayout (storedListTid)
import qualified Codegen.Calling as Calling
import Codegen.Calling (CallConvention(FprCall), FuelEntry(..), TransferResult(..))
import qualified Codegen.Call as Call
import qualified Codegen.Protocol as Protocol
import Codegen.Allocate
import Codegen.Bounds (Flow (..), Tok (..), analyse, reportLine)
import Codegen.Frame
import qualified Codegen.Stack as Stack
import Codegen.IR
import Codegen.Policy
import Codegen.Selected hiding (plain)
import qualified Codegen.Opcode as O
import Codegen.Target.X64.Forms (checkForms)
import Codegen.Target.X64.Render
import Codegen.Target.Common
import Codegen.Target.Select
import Control.Monad (forM_, unless, when)
import Control.Monad.State.Strict hiding (fix)
import Data.List (intercalate, isPrefixOf)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import qualified Data.Set as S

x64SelectionRev :: Int
x64SelectionRev = 43 -- G11: guarded OArithFits+OArithU reuse, immediate OArithFits and OBit (42: OBitVal)

-- Module ABI identity is independent of native selector/cache revisions.
x64InterfaceRev :: Int
x64InterfaceRev = 10

r :: String -> Phys
r = Phys

x64RegisterFile :: RegisterFile
x64RegisterFile = RegisterFile classOf (map r ["rsp", "rbp", "r11"])
  where
    classOf (Phys p) = M.lookup p x64RegisterClasses

calleeBudget, callerPool, allocScratch :: [Phys]
calleeBudget = map r ["rbx", "r12", "r13", "r14", "r15"]
callerPool = map r ["rax", "rcx", "rdx", "rsi", "rdi", "r8", "r9"]
allocScratch = map r ["r10", "r11"]

floatPoolRegs, floatScratch :: [Phys]
floatPoolRegs = [r ("xmm" ++ show n) | n <- floatPoolNumbers]
floatScratch = map r ["xmm6", "xmm7"]

-- what a tree or SSE2 pair step writes beyond its operands: its slot
-- (xmm8 + n for a tree, the lane register for a pair). A pooled value
-- live across the step is kept out of it.
floatClobbers :: SInstr -> SInstr
floatClobbers i = case (siOpcode i, siUses i) of
  (O.X64 (O.TreeLeaf _ _), [_, OI n]) -> slot (8 + n)
  (O.X64 (O.TreeNode _ _), [OI n]) -> slot (8 + n)
  (O.X64 (O.TreeCompare _ _), []) -> i {siClobbers = siClobbers i ++ [xmm 8, xmm 9]}
  (O.X64 O.PairLoad, [_, OI n]) -> slot n
  (O.X64 O.PairDuplicate, [_, OI n]) -> slot n
  (O.X64 (O.PairBinary _), [OI d, _, _]) -> slot d
  _ -> i
  where
    xmm n = r ("xmm" ++ show n)
    slot n = i {siClobbers = siClobbers i ++ [xmm n]}

-- ---- selected x86 forms ------------------------------------------------
plain :: O.Opcode -> [Operand] -> [Operand] -> SInstr
plain = plainOpcode
mov :: VReg -> VReg -> SInstr
mov d s = plain (O.X64 O.Move) [any' d] [any' s]
li :: VReg -> Integer -> SInstr
li d n = plain (O.X64 O.Literal) [any' d] [OI n]
la :: VReg -> AddressSymbol -> SInstr
la d s = plain (O.X64 O.Address) [any' d] [OAddr s]

rrr :: O.X64Op -> VReg -> VReg -> VReg -> SInstr
rrr op d a b = (plain (O.X64 op) [OV d (Tied 0)] [any' a, any' b]) {siFlags = FlagsDef}
rri :: O.X64Op -> VReg -> VReg -> Integer -> SInstr
rri op d s n = (plain (O.X64 op) [OV d (Tied 0)] [any' s, OI n]) {siFlags = FlagsDef}
addi :: VReg -> VReg -> Integer -> SInstr
addi d s n = plain (O.X64 O.AddImmediate) [any' d] [any' s, OI n]
tagw :: VReg -> VReg -> SInstr
tagw d s = plain (O.X64 O.TagWord) [any' d] [any' s]
ldrsw :: VReg -> VReg -> Integer -> SInstr
ldrsw d s off = plain (O.X64 O.LoadSigned32) [any' d] [any' s, OI off]
cmp :: VReg -> VReg -> SInstr
cmp a b = (plain (O.X64 O.Compare) [] [any' a, any' b]) {siFlags = FlagsDef}
cmpi :: VReg -> Integer -> SInstr
cmpi a n = (plain (O.X64 O.CompareImmediate) [] [any' a, OI n]) {siFlags = FlagsDef}
cset :: O.Condition -> VReg -> SInstr
cset cond d = (plain (O.X64 (O.Set cond)) [any' d] []) {siFlags = FlagsUse}
bcond :: O.Condition -> Label -> SInstr
bcond cond l = (plain (O.X64 (O.Branch cond)) [] [OL l]) {siFlags = FlagsUse, siControl = CondTo [l]}
testi :: VReg -> Integer -> SInstr
testi a n = (plain (O.X64 O.TestImmediate) [] [any' a, OI n]) {siFlags = FlagsDef}
cbz, cbnz :: VReg -> Label -> SInstr
cbz v l = (plain (O.X64 O.BranchZero) [] [any' v, OL l]) {siFlags = FlagsDef, siControl = CondTo [l]}
cbnz v l = (plain (O.X64 O.BranchNonzero) [] [any' v, OL l]) {siFlags = FlagsDef, siControl = CondTo [l]}
jump :: Label -> SInstr
jump l = (plain (O.X64 O.Jump) [] [OL l]) {siControl = JumpTo l}

shiftv :: O.X64Op -> VReg -> VReg -> VReg -> SInstr
shiftv op d a b = (plain (O.X64 op) [OV d (Tied 0)] [any' a, fix b (r "rcx")]) {siFlags = FlagsDef}

divide :: VReg -> VReg -> VReg -> SInstr
divide d a b = (plain (O.X64 O.Divide) [fix d (r "rax")] [fix a (r "rax"), any' b])
  {siImplicitDefs = [r "rdx"], siFlags = FlagsDef}

stageArgs :: CallConvention -> [VReg] -> Se ()
stageArgs convention args = do
  staged <- either refuse pure (Calling.stagedArguments Calling.X86_64 convention args)
  forM_ [(cell,v) | (Calling.NamedArgument cell,v)<-staged] $ \(cell,v) ->
    emitI ((plain (O.Common O.StoreCell) [] [any' v,OC cell]) {siImplicitDefs=[r "r10",r "r11"]})
  forM_ [(j,v) | (Calling.HartArgument j,v)<-staged] $ \(j,v) ->
    emitI ((plain (O.Common O.StoreSpill) [] [any' v,OI (toInteger j)]) {siImplicitDefs=[r "r10",r "r11"]})

emitCall :: CodeSymbol -> CallConvention -> [VReg] -> Maybe VReg -> Se ()
emitCall sym convention args res = do
  stageArgs convention args
  selected <- either refuse pure (Calling.selectTransfer Calling.X86_64 convention
    (maybe DiscardResult (const WordResult) res) sym args res
    ((plain (O.X64 O.Call) [] []) {siImplicitDefs=[r "rsp"],siFlags=FlagsDef}))
  emitI selected

emitKeepingCall :: CodeSymbol -> [VReg] -> VReg -> Se ()
emitKeepingCall sym args res = do
  stageArgs Calling.RuntimeCall args
  selected <- either refuse pure (Calling.selectTransfer Calling.X86_64 Calling.RuntimeCall WordResult sym args (Just res)
    ((plain (O.X64 O.Call) [] []) {siImplicitDefs=[r "rsp"],siFlags=FlagsDef}))
  emitI selected {siClobbers = [], siCalls = [Call sym PreservingRuntime]}

keepsRegisters :: X64Config -> Callee -> Bool
keepsRegisters cfg c = case calleeKind c of
  Foreign _ -> keepingEnabled cfg && length (calleeParams c) <= 3
    && any (`isPrefixOf` calleeName c) ["$vec.get", "$vec.at", "$vec.set", "$vec.put", "Vec.set", "Vec.put"]
  _ -> False

keepingEnabled :: X64Config -> Bool
keepingEnabled cfg = polProfile (cfgPolicy cfg) /= QosApp && tuneFpPool (cfgTune cfg)

-- C9 stage 1: annotate each preserving runtime call of an allocated body
-- with the caller-saved registers live across it (Allocate.liveAcross)
keepLive :: [Item] -> [Item]
keepLive items
  | not (or [keepingCall i | I i <- items]) = items
  | otherwise = go items (liveAcross items)
  where
    go (I i : rest) ((_, live) : ls)
      | keepingCall i = I i {siAnnotation = KeepsLive [p | p <- live, saves p]} : go rest ls
      | otherwise = I i : go rest ls
    go (it : rest) ls = it : go rest ls
    go [] _ = []
    saves p@(Phys n) = p `elem` callerSaved || M.lookup n x64RegisterClasses == Just FPR

emitCallProduct :: CodeSymbol -> CallConvention -> [VReg] -> [VReg] -> Se ()
emitCallProduct sym convention args results = do
  stageArgs convention args
  selected <- either refuse pure (Calling.selectProductTransfer Calling.X86_64 convention sym args results
    ((plain (O.X64 O.Call) [] []) {siImplicitDefs=[r "rsp"],siFlags=FlagsDef}))
  emitI selected

trapCall :: String -> Se ()
trapCall s = do
  selected <- either refuse pure (Calling.selectTransfer Calling.X86_64 Calling.RuntimeCall NeverReturns (CodeSymbol s) [] Nothing
    ((plain (O.X64 O.Call) [] []) {siImplicitDefs=[r "rsp"],siFlags=FlagsDef}))
  emitI selected

retProduct :: [VReg] -> Se ()
retProduct values = do
  places <- either refuse pure (Calling.resultPlaces Calling.X86_64 (FprCall NoFuel) (ProductResult (length values)))
  emitI ((plain (O.X64 O.Ret) [] (zipWith fix values places))
    {siImplicitDefs = map r ["r11", "rbp", "rsp"], siControl = Return})

ret :: VReg -> SInstr
ret v = (plain (O.X64 O.Ret) [] [fix v (r "rax")])
  {siImplicitDefs = map r ["r11", "rbp", "rsp"], siControl = Return}

emitTail :: CodeSymbol -> CallConvention -> [VReg] -> Se ()
emitTail sym convention args = do
  stageArgs convention args
  selected <- either refuse pure (Calling.selectTransfer Calling.X86_64 convention TailTransfer sym args Nothing
    ((plain (O.Common O.TailJump) [] []) {siImplicitDefs=map r ["r11","rbp","rsp"]}))
  emitI selected

entrySeq :: Protocol.EntryChecks -> Label -> SInstr
entrySeq checks base = Protocol.selectProtocol Calling.X86_64
  ((plain (O.Common (Protocol.entryOpcode checks)) [] []) {siAnnotation=EntryLabels base})

-- ---- selection ---------------------------------------------------------

data X64Facts = X64Facts
  { xfBase :: SelectFacts,
    xfImmediates :: M.Map VId Integer,
    xfImmediateOnly :: S.Set VId
  }

x64Facts :: Fn -> SelectFacts -> X64Facts
x64Facts fn base = X64Facts base immediates only
  where
    ops = [o | blk <- fnBlocks fn, Instr _ o <- bInstrs blk]
    terms = concat [termUses (bTerm blk) | blk <- fnBlocks fn]
    immediates = M.fromList [(v, n) | blk <- fnBlocks fn, Instr (Just (v, _)) (OConstInt n) <- bInstrs blk, abs n < 2 ^ (31 :: Int)]
    held = S.fromList (terms ++ [u | o <- ops, case o of OTag _ -> False; _ -> True, u <- opUses o, M.member u immediates, fmap (\(_, iv, _) -> iv) (immediateForm immediates o) /= Just u])
    only = M.keysSet immediates `S.difference` held

-- The instructions with an immediate form, and which operand is which:
-- (the register operand, the constant's value id, the constant).
immediateForm :: M.Map VId Integer -> Op -> Maybe (VId, VId, Integer)
immediateForm immediates = \case
  OCmp _ a b -> right a b
  OArith o a b | o `elem` [Add, Sub] -> case right a b of
    Nothing | o == Add -> right b a
    form -> form
  OArithFits o a b | o `elem` [Add, Sub] -> case right a b of
    Nothing | o == Add -> right b a
    form -> form
  OArithU o a b | o `elem` [Add, Sub] -> case right a b of
    Nothing | o == Add -> right b a
    form -> form
  OBit _ a b -> case right a b of
    Nothing -> right b a
    form -> form
  _ -> Nothing
  where
    right a b | a /= b, Just n <- M.lookup b immediates = Just (a, b, n)
              | otherwise = Nothing

select :: X64Config -> Fn -> Either String (SFn, S.Set VReg, S.Set (Int, Int), S.Set String, S.Set Integer)
select cfg fn =
  runSelect "x64" (cfgPolicy cfg) fn $ \base following ->
    let facts = x64Facts fn base
     in mapM_ (\(b, next) -> selectBlock cfg fn facts next b) following

selectBlock :: X64Config -> Fn -> X64Facts -> Maybe BId -> Block -> Se ()
selectBlock cfg fn facts next b = do
  emitL (blockLabel (bId b))
  rest <- checkBlockEntry (cfgPolicy cfg) (bId b == fnEntry fn) entrySeq b
  let base = xfBase facts
      run (Instr d (OCallProduct c as) : following) = do
        (results, more) <- either refuse pure (productCallResults c d following)
        emitCallProduct (calleeCodeSymbol c) (Calling.calleeCall (cfgPolicy cfg) c) (map vreg as) (map vreg results)
        run more
      run (Instr (Just (v, _)) (OConstInt _) : more) | S.member v (xfImmediateOnly facts) || S.member v (sfTagOnlyConsts base) = run more
      run (Instr (Just (v, _)) (OTag _) : more) | S.member v (sfLazyTags base) = run more
      run (Instr (Just (v, _)) (OArithU {}) : more) | S.member v (sfReusedArith base) = run more
      -- a byte address made for one load: the load takes base and index
      run (Instr (Just (p, _)) (OIndexByte a i) : Instr (Just (v, _)) (OLoadByte p' n) : more)
        | p == p', M.lookup p (sfUses base) == Just 1 = do
            emitI (plain (O.X64 O.LoadByteIndexed) [any' (vreg v)] [any' (vreg a), any' (vreg i), OI (fromIntegral n)])
            run more
      run (i : more) = selectInstr cfg facts i >> run more
      run [] = pure ()
      moves target args = filter (uncurry (/=)) (zip (M.findWithDefault [] target (sfBlockParams base)) (map vreg args))
      rawOfF v = M.lookup v (sfTagSrc base)
      fused = case (reverse rest, bTerm b) of
        (Instr (Just (p, _)) op : _, TCondBr p' t as e bs)
          | p == p', M.lookup p (sfUses base) == Just 1 -> case op of
              OCmp {} -> Just op
              OI64Cmp {} -> Just op
              OIsInt {} -> Just op
              ONot {} -> Just op
              ORegionRoom {} -> Just op
              OArithFits {} -> Just op
              OCmpVal _ a b' | isJust (rawOfF a) && isJust (rawOfF b') -> Just op
              OEqVal _ a b' | isJust (rawOfF a) || isJust (rawOfF b') -> Just op
              OVariantTest {} -> Just op
              OTagTest {} -> Just op
              OFloatCmp o _ _ | ordered o -> Just op
              OFloat32Cmp o _ _ | ordered o -> Just op
              OFloatCmpTree o _ _ | ordered o -> Just op
              OFloat32CmpTree o _ _ | ordered o -> Just op
              _ -> Nothing
        _ -> Nothing
  case (fused, bTerm b) of
    (Just op, TCondBr _ t as e bs) -> do
      run (init rest)
      let flags c = condBranchWith mov jump (sfBlockParams base) next (bcond c) (bcond (negateCond c)) t as e bs
          rawVF u = case M.lookup u (sfConsts base) of
            Just n -> do tmp <- freshV False; emitI (li tmp n); pure tmp
            Nothing -> pure (vreg u)
          taggedVF v = case rawOfF v of
            Just u | S.member v (sfLazyTags base) -> case M.lookup u (sfConsts base) of
              Just n -> do tmp <- freshV True; emitI (li tmp (2 * n + 1)); pure tmp
              Nothing -> do tmp <- freshV True; emitI (tagw tmp (vreg u)); pure tmp
            _ -> pure (vreg v)
      case op of
        OCmp o x y -> do
          case immediateForm (xfImmediates facts) op of
            Just (_, _, n) -> emitI (cmpi (vreg x) n)
            Nothing -> emitI (cmp (vreg x) (vreg y))
          flags (cmpCond o)
        OI64Cmp o x y -> do
          emitI (cmp (vreg x) (vreg y))
          flags (cmpCond o)
        OIsInt v -> do
          emitI (testi (vreg v) 1)
          flags O.NotEqual
        ONot p' -> condBranchWith mov jump (sfBlockParams base) next (cbz (vreg p')) (cbnz (vreg p')) t as e bs
        ORegionRoom mark -> do
          clock <- freshV False
          used <- freshV False
          scaled <- freshV False
          untagged <- freshV False
          emitI (plain (O.Common O.LoadSpill) [any' clock] [OI 58])
          emitI (rri O.ShiftRightArithmeticImmediate untagged (vreg mark) 1)
          emitI (rrr O.Subtract used clock untagged)
          emitI (rri O.ShiftLeftImmediate scaled used 3)
          emitI (cmpi scaled (65536 * 8))
          flags O.UnsignedBelow
        OArithFits o a b' -> testBranchWith O.NoOverflow $ \miss -> do
          tmp <- maybe (freshV False) (pure . vreg) (M.lookup (bId b) (sfReusedFits base))
          case immediateForm (xfImmediates facts) op of
            Just (x, _, n) -> emitI (addi tmp (vreg x) (if o == Sub then negate n else n))
            Nothing -> case o of
              Add -> emitI (rrr O.Add tmp (vreg a) (vreg b'))
              Sub -> emitI (rrr O.Subtract tmp (vreg a) (vreg b'))
              Mul -> emitI (rrr O.Multiply tmp (vreg a) (vreg b')) >> emitI (bcond O.Overflow miss)
              Div -> emitI (cbz (vreg b') miss) >> emitI (divide tmp (vreg a) (vreg b'))
          n <- freshV False
          emitI (rri O.ShiftLeftImmediate n tmp 1)
        OCmpVal o a b' | Just ua <- rawOfF a, Just ub <- rawOfF b' -> do
          case (M.lookup ua (sfConsts base), M.lookup ub (sfConsts base)) of
            (Nothing, Just n) -> cmpConst (vreg ua) n >> flags (cmpCond o)
            (Just n, Nothing) -> cmpConst (vreg ub) n >> flags (cmpCond (flipCmpOp o))
            _ -> do
              xa <- rawVF ua
              xb <- rawVF ub
              emitI (cmp xa xb)
              flags (cmpCond o)
        OEqVal eq a b' | Just ua <- rawOfF a, Just ub <- rawOfF b' -> do
          case (M.lookup ua (sfConsts base), M.lookup ub (sfConsts base)) of
            (Nothing, Just n) -> cmpConst (vreg ua) n
            (Just n, Nothing) -> cmpConst (vreg ub) n
            _ -> do
              xa <- rawVF ua
              xb <- rawVF ub
              emitI (cmp xa xb)
          flags (if eq then O.Equal else O.NotEqual)
        OEqVal eq a b' -> do
          case (rawOfF a >>= \u -> M.lookup u (sfConsts base), rawOfF b' >>= \u -> M.lookup u (sfConsts base)) of
            (Nothing, Just n) -> cmpConst (vreg a) (2 * n + 1)
            (Just n, Nothing) -> cmpConst (vreg b') (2 * n + 1)
            _ -> do
              ta <- taggedVF a
              tb <- taggedVF b'
              emitI (cmp ta tb)
          flags (if eq then O.Equal else O.NotEqual)
        OVariantTest tg c v | Just imm <- immediateNullary tg c -> do
          emitI (cmpi (vreg v) imm)
          flags O.Equal
        OVariantTest tg c v -> testBranch $ \miss -> do
          emitI (testi (vreg v) 7)
          emitI (bcond O.NotEqual miss)
          hdr <- freshV False
          emitI (plain (O.X64 O.LoadField) [any' hdr] [any' (vreg v), OI 0])
          cmpConst hdr (headerWord tg c)
        OTagTest tg c v | Just imm <- immediateNullary tg c -> do
          emitI (cmpi (vreg v) imm)
          flags O.Equal
        OTagTest tg c v
          | headerFits tg c -> testBranch $ \miss -> do
              emitI (testi (vreg v) 7)
              emitI (bcond O.NotEqual miss)
              hdr <- freshV False
              emitI (plain (O.X64 O.LoadField) [any' hdr] [any' (vreg v), OI 0])
              cmpConst hdr (headerWord tg c)
        OTagTest tg c v -> testBranch $ \miss -> do
          emitI (testi (vreg v) 7)
          emitI (bcond O.NotEqual miss)
          tid <- freshV False
          emitI (ldrsw tid (vreg v) 0)
          cmpConst tid (fromIntegral tg)
          emitI (bcond O.NotEqual miss)
          var <- freshV False
          emitI (ldrsw var (vreg v) 4)
          cmpConst var (fromIntegral c)
        OFloatCmp o x y -> floatTest flags O.Float64 o x y
        OFloat32Cmp o x y -> floatTest flags O.Float32 o x y
        OFloatCmpTree o x y -> treeTest flags O.Float64 o x y
        OFloat32CmpTree o x y -> treeTest flags O.Float32 o x y
        _ -> refuse "internal: an unfusable branch condition"
      where
        floatCond o = if o `elem` [Gt, Lt] then O.UnsignedAbove else O.UnsignedAboveEqual
        floatTest flags' w o x y = do
          let (l, r') = if o `elem` [Gt, Ge] then (x, y) else (y, x)
          emitI ((plain (O.X64 (O.FloatTest O.WordBits w)) [] [any' (vreg l), any' (vreg r')]) {siFlags = FlagsDef})
          flags' (floatCond o)
        treeTest flags' w o x y = do
          forM_ (ftreeScheduleAt 0 x ++ ftreeScheduleAt 1 y) $ \case
            FSLeaf v n -> emitI (plain (O.X64 (O.TreeLeaf O.WordBits w)) [] [any' (vreg v), OI (fromIntegral n)])
            FSNode f n -> emitI (plain (O.X64 (O.TreeNode w f)) [] [OI (fromIntegral n)])
          emitI ((plain (O.X64 (O.TreeTest w o)) [] []) {siFlags = FlagsDef})
          flags' (floatCond o)
        testBranch = testBranchWith O.Equal
        testBranchWith hitCond body
          | null movesE = body (blockLabel e) >> condBranchWith mov jump (sfBlockParams base) next (bcond hitCond) (bcond (negateCond hitCond)) t as e bs
          | otherwise = do
              miss <- freshL "miss"
              body miss
              let missEdge = parallelMovesWith mov movesE >> emitI (jump (blockLabel e))
                  hitEdge = parallelMovesWith mov movesT >> unless (Just t == next) (emitI (jump (blockLabel t)))
              if null movesT
                then do
                  emitI (bcond hitCond (blockLabel t))
                  emitL miss
                  parallelMovesWith mov movesE
                  unless (Just e == next) (emitI (jump (blockLabel e)))
                else if Just e == next
                  then do
                    emitI (bcond (negateCond hitCond) miss)
                    parallelMovesWith mov movesT
                    emitI (jump (blockLabel t))
                    emitL miss
                    parallelMovesWith mov movesE
                  else do
                    hit <- freshL "hit"
                    emitI (bcond hitCond hit)
                    emitL miss
                    missEdge
                    emitL hit
                    hitEdge
          where movesT = moves t as
                movesE = moves e bs
    _ -> do
      run rest
      selectTerm cfg fn facts next b

cmpConst :: VReg -> Integer -> Se ()
cmpConst v n
  | abs n < 2 ^ (31 :: Int) = emitI (cmpi v n)
  | otherwise = do
      want <- freshV False
      emitI (li want n)
      emitI (cmp v want)

ordered :: CmpOp -> Bool
ordered o = o `elem` [Lt, Gt, Le, Ge]

selectInstr :: X64Config -> X64Facts -> Instr -> Se ()
selectInstr cfg facts (Instr d op) = case op of
  OStackCheck -> refuse "internal: a stack check reached selection"
  OSafepoint -> freshL "tick" >>= emitI . entrySeq Protocol.FuelOnly
  OSafepointN n -> freshL "tick" >>= \l -> emitI ((entrySeq Protocol.FuelOnly l) {siOpcode = O.Common O.TickN, siUses = [OI (fromIntegral n)]})
  OSimdPair int e caps a -> do
    when (simdRegisters e > 7) (refuse "an SSE2 pair exceeds seven scratch temporaries")
    simdPair int e (map vreg caps) (vreg a)
  ORvvVlMax -> refuse "a RISC-V vector length on x86-64"
  ORvvLanes _ _ -> refuse "RISC-V vector lanes on x86-64"
  ORvvSumLoaded _ -> refuse "a RISC-V vector sum on x86-64"
  OAddress v -> def (\r' -> emitI (mov r' (vreg v)))
  OVectorView {} -> refuse "internal: a vector view reached selection unexpanded"
  OIndex a i -> def $ \r' -> do
    offset <- freshV False
    emitI (rri O.ShiftLeftImmediate offset (vreg i) 3)
    emitI (rrr O.Add r' (vreg a) offset)
  OIndexByte a i -> def (\r' -> emitI (rrr O.Add r' (vreg a) (vreg i)))
  OLoad _ a n -> def (\r' -> emitI (plain (O.X64 O.LoadField) [any' r'] [any' (vreg a), OI (fromIntegral n)]))
  OLoadByte a n -> def (\r' -> emitI (plain (O.X64 O.LoadByte) [any' r'] [any' (vreg a), OI (fromIntegral n)]))
  OStore _ a n v -> emitI (plain (O.X64 O.StoreField) [] [any' (vreg a), any' (vreg v), OI (fromIntegral n)])
  OSetField index obj val -> emitI (plain (O.X64 O.StoreField) [] [any' (vreg obj), any' (vreg val), OI (8 + 8 * fromIntegral index)])
  OConstInt n -> def (\r' -> emitI (li r' n))
  OHartCell j -> def (\r' -> emitI (plain (O.Common O.LoadSpill) [any' r'] [OI (fromIntegral j)]))
  ORegionRoom mark -> def $ \r' -> do
    clock <- freshV False
    used <- freshV False
    scaled <- freshV False
    untagged <- freshV False
    emitI (plain (O.Common O.LoadSpill) [any' clock] [OI 58])
    emitI (rri O.ShiftRightArithmeticImmediate untagged (vreg mark) 1)
    emitI (rrr O.Subtract used clock untagged)
    emitI (rri O.ShiftLeftImmediate scaled used 3)
    emitI (cmpi scaled (65536 * 8))
    emitI (cset O.UnsignedBelow r')
  OBits n -> def (\r' -> emitI (li r' n))
  ONullary t v -> def $ \r' -> case immediateNullary t v of
    Just imm -> emitI (li r' imm)
    Nothing -> nullarySymbol t v >>= emitI . la r'
  OString text -> def $ \rd -> do
    modify (\st -> st {selStrings = S.insert text (selStrings st)})
    emitI (la rd (StaticObject (stringLabel text)))
  OBigInt n -> def $ \rd -> do
    modify (\st -> st {selBigInts = S.insert n (selBigInts st)})
    emitI (la rd (StaticObject (bigIntLabel n)))
  OMake tid variant fields -> makeCell tid (Left variant) fields
  OMakeSpine ordinal fields
    | polProfile (cfgPolicy cfg)==HostedBase -> makeCell storedListTid (Right ordinal) fields
    | otherwise -> refuse "private stored lists require hosted Base"
  OReuse _ _ root fields -> def $ \rd -> do
    forM_ (zip [0..] fields) $ \(index, value) ->
      emitI (plain (O.X64 O.StoreField) [] [any' (vreg root), any' (vreg value), OI (8 + 8 * index)])
    emitI (mov rd (vreg root))
  OField index obj -> def $ \rd ->
    emitI (plain (O.X64 O.LoadField) [any' rd] [any' (vreg obj), OI (8 + 8 * fromIntegral index)])
  OStrLen str -> def $ \rd -> do
    tagged <- freshV True
    emitCall (CodeSymbol "fpr_g_strlen_call1") Calling.RuntimeCall [vreg str] (Just tagged)
    emitI (rri O.ShiftRightArithmeticImmediate rd tagged 1)
  OCharAt str index -> def $ \rd -> do
    shifted <- freshV False
    taggedIndex <- freshV True
    taggedResult <- freshV True
    emitI (rri O.ShiftLeftImmediate shifted (vreg index) 1)
    emitI (rri O.OrImmediate taggedIndex shifted 1)
    emitCall (CodeSymbol "fpr_g_charAt_call2") Calling.RuntimeCall [vreg str, taggedIndex] (Just taggedResult)
    emitI (rri O.ShiftRightArithmeticImmediate rd taggedResult 1)
  OSymbol sym -> def (\r' -> emitI (la r' (ExternalAddress sym)))
  OFunValue n -> def (\r' -> emitI (la r' (StaticObject ("fpr_obj_" ++ mangleName n))))
  OApply f as -> def $ \rd -> do
    forM_ (f : as) $ \v -> emitI (Protocol.selectProtocol Calling.X86_64 (plain (O.X64 O.Push) [] [any' (vreg v)]))
    emitI (Protocol.selectProtocol Calling.X86_64 (plain (O.X64 O.ApplyN) [fix rd (r "rax")] [OI (fromIntegral (length as))]))
  OTag v | Just n <- M.lookup v (sfConsts base) -> def (\r' -> emitI (li r' (2 * n + 1)))
  OTag v -> def (\r' -> emitI (tagw r' (vreg v)))
  OUntag v -> def (\r' -> emitI (rri O.ShiftRightArithmeticImmediate r' (vreg v) 1))
  OSarImm v k -> def (\r' -> emitI (rri O.ShiftRightArithmeticImmediate r' (vreg v) (toInteger k)))
  OShlImm v k -> def (\r' -> emitI (rri O.ShiftLeftImmediate r' (vreg v) (toInteger k)))
  OBoolOf p -> def $ \r' -> do
    sh <- freshV False
    emitI (rri O.ShiftLeftImmediate sh (vreg p) 8)
    emitI (addi r' sh 10)
  OTruth v -> def (\r' -> emitI (rri O.ShiftRightArithmeticImmediate r' (vreg v) 8))
  ONot p -> def (\r' -> emitI (rri O.XorImmediate r' (vreg p) 1))
  OIsInt v -> def (\r' -> emitI (rri O.AndImmediate r' (vreg v) 1))
  OTagTest t c v | Just imm <- immediateNullary t c -> def $ \r' -> do
    emitI (cmpi (vreg v) imm)
    emitI (cset O.Equal r')
  OTagTest t c v -> def $ \r' -> do
    miss <- freshL "tagno"
    done <- freshL "tagdone"
    bit <- freshV False
    emitI (rri O.AndImmediate bit (vreg v) 7)
    emitI (cbnz bit miss)
    tid <- freshV False
    want <- freshV False
    emitI (ldrsw tid (vreg v) 0)
    emitI (li want (fromIntegral t))
    emitI (cmp tid want)
    emitI (bcond O.NotEqual miss)
    var <- freshV False
    wantv <- freshV False
    emitI (ldrsw var (vreg v) 4)
    emitI (li wantv (fromIntegral c))
    emitI (cmp var wantv)
    emitI (cset O.Equal r')
    emitI (jump done)
    emitL miss
    emitI (li r' 0)
    emitL done
  OVariantTest t c v | Just imm <- immediateNullary t c -> def $ \r' -> do
    emitI (cmpi (vreg v) imm)
    emitI (cset O.Equal r')
  OVariantTest t c v -> def $ \r' -> do
    miss <- freshL "varno"
    done <- freshL "vardone"
    bit <- freshV False
    emitI (rri O.AndImmediate bit (vreg v) 7)
    emitI (cbnz bit miss)
    hdr <- freshV False
    want <- freshV False
    emitI (plain (O.X64 O.LoadField) [any' hdr] [any' (vreg v), OI 0])
    emitI (li want (headerWord t c))
    emitI (cmp hdr want)
    emitI (cset O.Equal r')
    emitI (jump done)
    emitL miss
    emitI (li r' 0)
    emitL done
  OVariantOf t v -> def $ \r' -> do
    miss <- freshL "vofno"
    done <- freshL "vofdone"
    emitI (testi (vreg v) 7)
    emitI (bcond O.NotEqual miss)
    tid <- freshV False
    emitI (ldrsw tid (vreg v) 0)
    cmpConst tid (fromIntegral t)
    emitI (bcond O.NotEqual miss)
    emitI (ldrsw r' (vreg v) 4)
    emitI (jump done)
    emitL miss
    emitI (li r' (-1))
    emitL done
  OKernelArith o a b -> def (\r' -> arith True o r' (vreg a) (vreg b))
  OArith o _ _ | Just (x, _, n) <- immediateForm (xfImmediates facts) op -> def (\r' -> arithImm o r' (vreg x) n)
  OArith o a b -> def (\r' -> arith False o r' (vreg a) (vreg b))
  OArithFits o a b -> def (\r' -> do
    no <- freshL "nofit"
    done <- freshL "fitdone"
    t <- freshV False
    case immediateForm (xfImmediates facts) op of
      Just (x, _, n) -> emitI (addi t (vreg x) (if o == Sub then negate n else n))
      Nothing -> case o of
        Add -> emitI (rrr O.Add t (vreg a) (vreg b))
        Sub -> emitI (rrr O.Subtract t (vreg a) (vreg b))
        Mul -> emitI (rrr O.Multiply t (vreg a) (vreg b)) >> emitI (bcond O.Overflow no)
        Div -> emitI (cbz (vreg b) no) >> emitI (divide t (vreg a) (vreg b))
    n <- freshV False
    emitI (rri O.ShiftLeftImmediate n t 1)
    emitI (bcond O.Overflow no)
    emitI (li r' 1)
    emitI (jump done)
    emitL no
    emitI (li r' 0)
    emitL done)
  OArithVal o a b | Just ua <- rawOf a, Just ub <- rawOf b -> def (\r' -> arithSmall o r' (Just ua) (Just ub) a b)
  OArithVal Add a b | Just k <- constOf b -> def (\r' -> addConst r' (vreg a) (2 * k) a b Add)
  OArithVal Add a b | Just k <- constOf a -> def (\r' -> addConst r' (vreg b) (2 * k) a b Add)
  OArithVal Sub a b | Just k <- constOf b, k /= -(2 ^ (62 :: Int)) -> def (\r' -> addConst r' (vreg a) (negate (2 * k)) a b Sub)
  OArithVal o a b | Just ua <- rawOf a -> def (\r' -> arithSmall o r' (Just ua) Nothing a b)
  OArithVal o a b | Just ub <- rawOf b -> def (\r' -> arithSmall o r' Nothing (Just ub) a b)
  OArithVal o a b -> def (\r' -> arithVal o r' (vreg a) (vreg b))
  OArithU o _ _ | Just (x, _, n) <- immediateForm (xfImmediates facts) op ->
    def (\r' -> emitI (addi r' (vreg x) (if o == Sub then negate n else n)))
  OArithU o a b -> def (\r' -> case o of
    Add -> emitI (rrr O.Add r' (vreg a) (vreg b))
    Sub -> emitI (rrr O.Subtract r' (vreg a) (vreg b))
    Mul -> emitI (rrr O.Multiply r' (vreg a) (vreg b))
    _ -> arith False o r' (vreg a) (vreg b))
  OBit o _ _ | Just (x, _, n) <- immediateForm (xfImmediates facts) op ->
    def (\r' -> emitI (rri (bitImmX64 o) r' (vreg x) n))
  OBit o a b -> def (\r' -> emitI (rrr (bitX64 o) r' (vreg a) (vreg b)))
  OBitVal o a b | Just ua <- rawOf a, Just ub <- rawOf b -> def $ \r' -> do
    xa <- rawV ua
    xb <- rawV ub
    t <- freshV False
    emitI (rrr (bitX64 o) t xa xb)
    emitI (tagw r' t)
  OBitVal o a b | isJust (rawOf a) || isJust (rawOf b) -> def $ \r' -> do
    slow <- freshL "bitslow"
    done <- freshL "bitdone"
    let other = if isJust (rawOf a) then b else a
    emitI (testi (vreg other) 1)
    emitI (bcond O.Equal slow)
    xo <- freshV False
    emitI (rri O.ShiftRightArithmeticImmediate xo (vreg other) 1)
    let side v = maybe (pure xo) rawV (rawOf v)
    sa <- side a
    sb <- side b
    t <- freshV False
    emitI (rrr (bitX64 o) t sa sb)
    emitI (tagw r' t)
    emitI (jump done)
    emitL slow
    ta <- taggedV a
    tb <- taggedV b
    exactCall ("fpr_g_" ++ bitName o ++ "_call2") [ta, tb] r'
    emitL done
  OBitVal o a b -> def $ \r' -> do
    slow <- freshL "bitslow"
    done <- freshL "bitdone"
    both <- freshV False
    bit <- freshV False
    xa <- freshV False
    yb <- freshV False
    t <- freshV False
    emitI (rrr O.And both (vreg a) (vreg b))
    emitI (rri O.AndImmediate bit both 1)
    emitI (cbz bit slow)
    emitI (rri O.ShiftRightArithmeticImmediate xa (vreg a) 1)
    emitI (rri O.ShiftRightArithmeticImmediate yb (vreg b) 1)
    emitI (rrr (bitX64 o) t xa yb)
    emitI (tagw r' t)
    emitI (jump done)
    emitL slow
    exactCall ("fpr_g_" ++ bitName o ++ "_call2") [vreg a, vreg b] r'
    emitL done
  OI64Arith o a b -> def (\r' -> emitI (rrr (case o of Add -> O.Add; Sub -> O.Subtract; _ -> O.Multiply) r' (vreg a) (vreg b)))
  OI64Bit o a b -> def (\r' -> emitI (rrr (case o of BAnd -> O.And; BOr -> O.Or; BXor -> O.Xor) r' (vreg a) (vreg b)))
  OI64Cmp o a b -> def $ \r' -> do
    emitI (cmp (vreg a) (vreg b))
    emitI (cset (cmpCond o) r')
  OFloatBin o a b -> def (\r' -> emitI (plain (O.X64 (O.FloatBinary O.WordBits O.Float64 o)) [any' r'] [any' (vreg a), any' (vreg b)]))
  OFloatOfInt a -> def (\r' -> emitI (plain (O.X64 (O.IntToFloat O.WordBits)) [any' r'] [any' (vreg a)]))
  OFloatCmp o a b -> def (\r' -> emitI ((plain (O.X64 (O.FloatCompare O.WordBits O.Float64 o)) [any' r'] [any' (vreg a), any' (vreg b)]) {siFlags = FlagsDef}))
  OFloat32Bin o a b -> def (\r' -> emitI (plain (O.X64 (O.FloatBinary O.WordBits O.Float32 o)) [any' r'] [any' (vreg a), any' (vreg b)]))
  OFloatCmpTree o x y -> def (\r' -> do
    forM_ (ftreeScheduleAt 0 x ++ ftreeScheduleAt 1 y) $ \case
      FSLeaf v n -> emitI (plain (O.X64 (O.TreeLeaf O.WordBits O.Float64)) [] [any' (vreg v), OI (fromIntegral n)])
      FSNode f n -> emitI (plain (O.X64 (O.TreeNode O.Float64 f)) [] [OI (fromIntegral n)])
    emitI ((plain (O.X64 (O.TreeCompare O.Float64 o)) [any' r'] []) {siFlags = FlagsDef}))
  OFloat32CmpTree o x y -> def (\r' -> do
    forM_ (ftreeScheduleAt 0 x ++ ftreeScheduleAt 1 y) $ \case
      FSLeaf v n -> emitI (plain (O.X64 (O.TreeLeaf O.WordBits O.Float32)) [] [any' (vreg v), OI (fromIntegral n)])
      FSNode f n -> emitI (plain (O.X64 (O.TreeNode O.Float32 f)) [] [OI (fromIntegral n)])
    emitI ((plain (O.X64 (O.TreeCompare O.Float32 o)) [any' r'] []) {siFlags = FlagsDef}))
  OFloatTree t -> def (\r' -> do
    let (steps, root) = ftreeSchedule t
    forM_ steps $ \case
      FSLeaf v n -> emitI (plain (O.X64 (O.TreeLeaf O.WordBits O.Float64)) [] [any' (vreg v), OI (fromIntegral n)])
      FSNode o n -> emitI (plain (O.X64 (O.TreeNode O.Float64 o)) [] [OI (fromIntegral n)])
    emitI (plain (O.X64 (O.TreeOutput O.WordBits O.Float64)) [any' r'] [OI (fromIntegral root)]))
  OFloat32Tree t -> def (\r' -> do
    let (steps, root) = ftreeSchedule t
    forM_ steps $ \case
      FSLeaf v n -> emitI (plain (O.X64 (O.TreeLeaf O.WordBits O.Float32)) [] [any' (vreg v), OI (fromIntegral n)])
      FSNode o n -> emitI (plain (O.X64 (O.TreeNode O.Float32 o)) [] [OI (fromIntegral n)])
    emitI (plain (O.X64 (O.TreeOutput O.WordBits O.Float32)) [any' r'] [OI (fromIntegral root)]))
  OFloat32Cmp o a b -> def (\r' -> emitI ((plain (O.X64 (O.FloatCompare O.WordBits O.Float32 o)) [any' r'] [any' (vreg a), any' (vreg b)]) {siFlags = FlagsDef}))
  OShift o a b -> def (\r' -> shift o r' (vreg a) (vreg b))
  OCmp o a b -> def $ \r' -> do
    case immediateForm (xfImmediates facts) op of
      Just (_, _, n) -> emitI (cmpi (vreg a) n)
      Nothing -> emitI (cmp (vreg a) (vreg b))
    emitI (cset (cmpCond o) r')
  OCmpVal o a b | Just ua <- rawOf a, Just ub <- rawOf b -> def $ \r' -> do
    xa <- rawV ua
    xb <- rawV ub
    emitI (cmp xa xb)
    emitI (cset (cmpCond o) r')
  OCmpVal o a b | isJust (rawOf a) || isJust (rawOf b) -> def $ \r' -> do
    slow <- freshL "cmpslow"
    done <- freshL "cmpdone"
    let other = if isJust (rawOf a) then b else a
    emitI (testi (vreg other) 1)
    emitI (bcond O.Equal slow)
    xo <- freshV False
    emitI (rri O.ShiftRightArithmeticImmediate xo (vreg other) 1)
    let side v = maybe (pure xo) rawV (rawOf v)
    sa <- side a
    sb <- side b
    emitI (cmp sa sb)
    emitI (cset (cmpCond o) r')
    emitI (jump done)
    emitL slow
    ta <- taggedV a
    tb <- taggedV b
    res <- freshV True
    exactCall ("fpr_prim_fn_" ++ mangleName (cmpSym o)) [ta, tb] res
    emitI (rri O.ShiftRightArithmeticImmediate r' res 8)
    emitL done
  OCmpVal o a b -> def $ \r' -> do
    slow <- freshL "cmpslow"
    done <- freshL "cmpdone"
    both <- freshV False
    bit <- freshV False
    emitI (rrr O.And both (vreg a) (vreg b))
    emitI (rri O.AndImmediate bit both 1)
    emitI (cbz bit slow)
    emitI (cmp (vreg a) (vreg b))
    emitI (cset (cmpCond o) r')
    emitI (jump done)
    emitL slow
    res <- freshV True
    exactCall ("fpr_prim_fn_" ++ mangleName (cmpSym o)) [vreg a, vreg b] res
    emitI (rri O.ShiftRightArithmeticImmediate r' res 8)
    emitL done
  OEqVal eq a b | Just ua <- rawOf a, Just ub <- rawOf b -> def $ \r' -> do
    xa <- rawV ua
    xb <- rawV ub
    emitI (cmp xa xb)
    emitI (cset (if eq then O.Equal else O.NotEqual) r')
  OEqVal eq a b | isJust (rawOf a) || isJust (rawOf b) -> def $ \r' -> do
    ta <- taggedV a
    tb <- taggedV b
    emitI (cmp ta tb)
    emitI (cset (if eq then O.Equal else O.NotEqual) r')
  OEqVal eq a b -> def $ \r' -> do
    slow <- freshL "eqslow"
    done <- freshL "eqdone"
    both <- freshV False
    bit <- freshV False
    emitI (rrr O.And both (vreg a) (vreg b))
    emitI (rri O.AndImmediate bit both 1)
    emitI (cbz bit slow)
    emitI (cmp (vreg a) (vreg b))
    emitI (cset (if eq then O.Equal else O.NotEqual) r')
    emitI (jump done)
    emitL slow
    res <- freshV True
    exactCall ("fpr_prim_fn_" ++ mangleName (if eq then "==" else "!=")) [vreg a, vreg b] res
    emitI (rri O.ShiftRightArithmeticImmediate r' res 8)
    emitL done
  OCallProduct _ _ -> refuse "internal: a product call outside its result packet"
  OResult _ -> refuse "internal: a product word without its call"
  OCall c as -> do
    when (length as > arityCeiling) (refuse ("a call with more than " ++ show arityCeiling ++ " arguments"))
    if keepsRegisters cfg c
      then def (\r' -> emitKeepingCall (calleeCodeSymbol c) (map vreg as) r')
      else def (\r' -> emitCall (calleeCodeSymbol c) (Calling.calleeCall (cfgPolicy cfg) c) (map vreg as) (Just r'))
  where
    base = xfBase facts
    makeCell tid variant fields = def $ \rd -> do
      let literal n = do r' <- freshV False; emitI (li r' (fromIntegral n)); pure r'
          storeHeader offset h = emitI (plain (O.X64 O.StoreHeader) [] [any' rd, any' h, OI offset])
          raw = 8 + 8 * fromIntegral (length fields)
      case bumpCellFor (cfgPolicy cfg) raw of
        Just _ | bumpAllocates (cfgPolicy cfg) && cfgHart cfg /= HartBorrow -> do
          l <- freshL "bump"
          emitI (Protocol.selectProtocol Calling.X86_64 ((plain (O.Common O.BumpAlloc) [any' rd] [OI raw]) {siAnnotation = EntryLabels l}))
        _ -> do
          size <- freshV False
          emitI (li size raw)
          emitCall (CodeSymbol "fpr_alloc") Calling.RuntimeCall [size] (Just rd)
      storeHeader 0 =<< literal tid
      header <- case variant of
        Left v -> literal v
        Right v -> do
          shifted <- freshV False
          emitI (rri O.ShiftLeftImmediate shifted (vreg v) 3)
          if length fields==2 then pure shifted else do
            extra <- literal (length fields-2)
            encoded <- freshV False
            emitI (rrr O.Add encoded shifted extra)
            pure encoded
      storeHeader 4 header
      forM_ (zip [0..] fields) $ \(index, value) ->
        emitI (plain (O.X64 O.StoreField) [] [any' rd, any' (vreg value), OI (8 + 8 * index)])
    def k = case d of
      Just (v, _) -> k (vreg v)
      Nothing -> refuse ("internal: " ++ take 20 (show op) ++ " without a definition")
    simdPair int e caps basePtr = do
      trap <- freshL "lanes"
      done <- freshL "lanesok"
      emitI (plain (O.X64 O.PairLoad) [] [any' basePtr, OI 8])
      (res,_) <- simdGo caps e (9 :: Int)
      emitI (plain (O.X64 O.PairStore) [] [any' basePtr, OI (fromIntegral res)])
      when int $ forM_ [0,8] $ \off -> do
        t <- freshV False
        emitI (plain (O.X64 O.LoadField) [any' t] [any' basePtr, OI off])
        fit t trap
      emitI (jump done)
      emitL trap
      trapCall "fpr_int_overflow_kernel"
      emitL done
    simdGo caps e next = case e of
      SLane -> pure (8,next)
      SCapture n -> do
        emitI (plain (O.X64 O.PairDuplicate) [] [any' (caps !! n), OI (fromIntegral next)])
        pure (next,next+1)
      SConst n -> do
        t <- freshV False
        emitI (li t n)
        emitI (plain (O.X64 O.PairDuplicate) [] [any' t, OI (fromIntegral next)])
        pure (next,next+1)
      SInt sop a b -> case sop of
        Add -> simdBinary caps O.PairAdd a b next
        Sub -> simdBinary caps O.PairSub a b next
        _ -> refuse "an SSE2 Int pair supports only add/subtract"
      SFloat sop a b -> case sop of
        FAdd -> simdBinary caps O.PairFloatAdd a b next
        FSub -> simdBinary caps O.PairFloatSub a b next
        FMul -> simdBinary caps O.PairFloatMul a b next
        FDiv -> refuse "an SSE2 pair division is outside the SIMD proof"
        FSqrt -> refuse "an SSE2 pair square root is outside the SIMD proof"
    simdBinary caps sop a b next = do
      (ra,n1) <- simdGo caps a next
      (rb,n2) <- simdGo caps b n1
      emitI (plain (O.X64 (O.PairBinary sop)) [] [OI (fromIntegral n2),OI (fromIntegral ra),OI (fromIntegral rb)])
      pure (n2,n2+1)
    arithImm o r' a n = do
      slow <- freshL "slow"
      done <- freshL "done"
      emitI (addi r' a (if o == Sub then negate n else n))
      fits r' done
      emitL slow
      b <- freshV False
      emitI (li b n)
      retagged o r' a b
      emitL done
    fits r' done = do
      n <- freshV False
      emitI (rri O.ShiftLeftImmediate n r' 1)
      emitI (bcond O.NoOverflow done)
    retagged o r' a b = do
      ta' <- freshV True
      tb' <- freshV True
      emitI (tagw ta' a)
      emitI (tagw tb' b)
      res <- freshV True
      if keepingEnabled cfg
        then emitKeepingCall (CodeSymbol (primSymbol o)) [ta', tb'] res
        else emitCall (CodeSymbol (primSymbol o)) Calling.RuntimeCall [ta', tb'] (Just res)
      emitI (rri O.ShiftRightArithmeticImmediate r' res 1)
    bitX64 = \case BAnd -> O.And; BOr -> O.Or; BXor -> O.Xor
    bitImmX64 = \case BAnd -> O.AndImmediate; BOr -> O.OrImmediate; BXor -> O.XorImmediate
    exactCall sym args res =
      if cfgFrames cfg && keepingEnabled cfg
        then emitKeepingCall (CodeSymbol sym) args res
        else emitCall (CodeSymbol sym) Calling.RuntimeCall args (Just res)
    rawOf v = M.lookup v (sfTagSrc base)
    constOf v = rawOf v >>= \u -> M.lookup u (sfConsts base)
    rawV u = case M.lookup u (sfConsts base) of
      Just n -> do
        t <- freshV False
        emitI (li t n)
        pure t
      Nothing -> pure (vreg u)
    taggedV v = case rawOf v of
      Just u | S.member v (sfLazyTags base) -> case M.lookup u (sfConsts base) of
        Just n -> do
          t <- freshV True
          emitI (li t (2 * n + 1))
          pure t
        Nothing -> do
          t <- freshV True
          emitI (tagw t (vreg u))
          pure t
      _ -> pure (vreg v)
    rawKernel o t xa yb slow = case o of
      Add -> emitI (rrr O.Add t xa yb) >> fit t slow
      Sub -> emitI (rrr O.Subtract t xa yb) >> fit t slow
      Mul -> emitI (rrr O.Multiply t xa yb) >> emitI (bcond O.Overflow slow) >> fit t slow
      Div -> do
        emitI (cbz yb slow)
        ok <- freshL "avfdivok"
        p <- freshV False
        remV <- freshV False
        xr <- freshV False
        emitI (divide t xa yb)
        emitI (rrr O.Multiply p t yb)
        emitI (rrr O.Subtract remV xa p)
        emitI (cbz remV ok)
        emitI (rrr O.Xor xr remV yb)
        emitI (cmpi xr 0)
        emitI (bcond (cmpCond Ge) ok)
        emitI (addi t t (-1))
        emitL ok
        fit t slow
    arithSmall o r' ma mb a b = do
      slow <- freshL "asslow"
      done <- freshL "asdone"
      case [v | (v, Nothing) <- [(a, ma), (b, mb)]] of
        [v] -> emitI (testi (vreg v) 1) >> emitI (bcond O.Equal slow)
        _ -> pure ()
      let rawSide v m = case m of
            Just u -> rawV u
            Nothing -> do
              x <- freshV False
              emitI (rri O.ShiftRightArithmeticImmediate x (vreg v) 1)
              pure x
      xa <- rawSide a ma
      yb <- rawSide b mb
      t <- freshV False
      rawKernel o t xa yb slow
      emitI (tagw r' t)
      emitI (jump done)
      emitL slow
      ta <- taggedV a
      tb <- taggedV b
      exactCall (primSymbol o) [ta, tb] r'
      emitL done
    addConst r' x d' oa ob o = do
      slow <- freshL "acslow"
      done <- freshL "acdone"
      emitI (testi x 1)
      emitI (bcond O.Equal slow)
      if d' == 0
        then emitI (mov r' x)
        else do
          dv <- freshV False
          t <- freshV False
          emitI (li dv d')
          emitI (rrr O.Add t x dv)
          emitI (bcond O.Overflow slow)
          emitI (mov r' t)
      emitI (jump done)
      emitL slow
      ta <- taggedV oa
      tb <- taggedV ob
      exactCall (primSymbol o) [ta, tb] r'
      emitL done
    arithVal o r' a b = do
      slow <- freshL "avslow"
      done <- freshL "avdone"
      both <- freshV False
      bit <- freshV False
      emitI (rrr O.And both a b)
      emitI (rri O.AndImmediate bit both 1)
      emitI (cbz bit slow)
      xa <- freshV False
      yb <- freshV False
      t <- freshV False
      emitI (rri O.ShiftRightArithmeticImmediate xa a 1)
      emitI (rri O.ShiftRightArithmeticImmediate yb b 1)
      rawKernel o t xa yb slow
      emitI (tagw r' t)
      emitI (jump done)
      emitL slow
      exactCall (primSymbol o) [a, b] r'
      emitL done
    arith kernel o r' a b = do
      slow <- freshL "slow"
      done <- freshL "done"
      t <- freshV False
      case o of
        Add -> emitI (rrr O.Add r' a b) >> fits r' done
        Sub -> emitI (rrr O.Subtract r' a b) >> fits r' done
        Mul -> do
          emitI (rrr O.Multiply t a b)
          emitI (bcond O.Overflow slow)
          fit t slow
        Div -> do
          emitI (cbz b slow)
          ok <- freshL "fdivok"
          p <- freshV False
          remV <- freshV False
          xr <- freshV False
          emitI (divide t a b)
          emitI (rrr O.Multiply p t b)
          emitI (rrr O.Subtract remV a p)
          emitI (cbz remV ok)
          emitI (rrr O.Xor xr remV b)
          emitI (cmpi xr 0)
          emitI (bcond (cmpCond Ge) ok)
          emitI (addi t t (-1))
          emitL ok
          fit t slow
      when (o `elem` [Mul, Div]) $ do
        emitI (mov r' t)
        emitI (jump done)
      emitL slow
      if kernel then do
        zero <- freshL "kernelzero"
        when (o == Div) (emitI (cbz b zero))
        trapCall "fpr_int_overflow_kernel"
        when (o == Div) $ do
          emitL zero
          trapCall "fpr_div_zero_kernel"
        emitI (li r' 0)
      else retagged o r' a b
      emitL done
    fit t slow = do
      n <- freshV False
      emitI (rri O.ShiftLeftImmediate n t 1)
      emitI (bcond O.Overflow slow)
    shift o r' a b = do
      slow <- freshL "shslow"
      done <- freshL "shdone"
      t <- freshV False
      emitI (cmpi b 64)
      emitI (bcond O.UnsignedAboveEqual slow)
      emitI (shiftv (case o of Shl -> O.ShiftLeft; Shr -> O.ShiftRight) t a b)
      emitI (rri O.SignExtend63 r' t 0)
      emitI (jump done)
      emitL slow
      ta <- freshV False
      ta' <- freshV True
      tb <- freshV False
      tb' <- freshV True
      emitI (rri O.ShiftLeftImmediate ta a 1)
      emitI (rri O.OrImmediate ta' ta 1)
      emitI (rri O.ShiftLeftImmediate tb b 1)
      emitI (rri O.OrImmediate tb' tb 1)
      res <- freshV True
      emitCall (CodeSymbol ("fpr_g_" ++ mangleName (shiftName o) ++ "_call2")) Calling.RuntimeCall [ta', tb'] (Just res)
      emitI (rri O.ShiftRightArithmeticImmediate r' res 1)
      emitL done

selectTerm :: X64Config -> Fn -> X64Facts -> Maybe BId -> Block -> Se ()
selectTerm cfg fn facts nextBlock b = case bTerm b of
  TRet v -> emitI (ret (vreg v))
  TRetProduct vs -> retProduct (map vreg vs)
  TBr target as
    | target == fnEntry fn ->
        emitTail (CodeSymbol (functionSymbol (fnName fn))) (FprCall TicksFuel) (map vreg as)
    | otherwise -> do
        parallelMovesWith mov (zip (paramsOf target) (map vreg as))
        unless (Just target == nextBlock) (emitI (jump (blockLabel target)))
  TCondBr p t as e bs -> condBranchWith mov jump (sfBlockParams (xfBase facts)) nextBlock (cbnz (vreg p)) (cbz (vreg p)) t as e bs
  TTailCall c as -> do
    when (length as > arityCeiling) (refuse ("a tail call with more than " ++ show arityCeiling ++ " arguments"))
    emitTail (calleeCodeSymbol c) (Calling.calleeCall (cfgPolicy cfg) c) (map vreg as)
  TUnreachable msg -> do
    modify (\s -> s {selStrings = S.insert msg (selStrings s)})
    emitI (Protocol.selectProtocol Calling.X86_64 (plain (O.X64 O.Panic) [] [OAddr (StaticObject (stringLabel msg))]))
  where
    paramsOf bid = M.findWithDefault [] bid (sfBlockParams (xfBase facts))

allocConfig :: Bool -> Maybe CodeSymbol -> S.Set VReg -> AllocConfig
allocConfig split self managed = AllocConfig
  { acCalleeSaved = calleeBudget,
    acCallerSaved = callerPool ++ floatPoolRegs,
    acScratch = allocScratch ++ floatScratch,
    acPreserved = map r ["rbp", "rsp"],
    acArrival = \params ->
      let placed=Calling.arrivalArguments Calling.X86_64 params
      in plain (O.Common O.Params) [fix v p | (Calling.ArgumentRegister p,v)<-placed] []
        : [plain (O.Common O.LoadCell) [any' v] [OC cell] | (Calling.NamedArgument cell,v)<-placed]
        ++ [plain (O.Common O.LoadSpill) [any' v] [OI (toInteger j)] | (Calling.HartArgument j,v)<-placed],
    acLoad = \p ref -> plain (O.X64 O.FrameLoad) [OP p] [OF ref 0],
    acStore = \p ref -> plain (O.X64 O.FrameStore) [] [OP p, OF ref 0],
    acMove = \d s' -> plain (O.X64 (if rfClassOf x64RegisterFile d == Just FPR || rfClassOf x64RegisterFile s' == Just FPR then O.FloatMove else O.Move)) [OP d] [OP s'],
    acSlot = \n v -> frameObj n 8 8 (SpillSlot n) (S.member v managed),
    acEarlyDef = \i -> siOpcode i `elem` [O.X64 O.Divide, O.Common O.StoreSpill, O.Common O.StoreCell],
    acClassOf = rfClassOf x64RegisterFile,
    acSelfLoop = self,
    acSpillMoves = split,
    acColdCall = \i -> split && keepingCall i }

floatPool :: SFn -> SFn
floatPool fn0
  | not (any floatItem (sfBody fn0)) = fn0
  | otherwise = fn {sfBody = map clobbering (forwardOutputs (evalState (concat <$> mapM item (sfBody fn)) (start, M.empty)))}
  where
    (fn, hoisted) = hoistFloatParams floatContext fn0
    clobbering (I i) = I (floatClobbers i)
    clobbering l = l
    floatItem (I i) = floatingDef (siOpcode i) || floatContext (siOpcode i)
    floatItem _ = False
    produced = S.fromList [v | I i <- sfBody fn, floatingDef (siOpcode i), OV v _ <- siDefs i]
    floatingDef = \case
      O.X64 (O.FloatBinary O.WordBits O.Float64 _) -> True
      O.X64 (O.TreeOutput O.WordBits O.Float64) -> True
      O.X64 (O.IntToFloat O.WordBits) -> True
      _ -> False
    floatContext = \case
      O.X64 (O.FloatBinary O.WordBits O.Float64 _) -> True
      O.X64 (O.FloatCompare O.WordBits O.Float64 _) -> True
      O.X64 (O.FloatTest O.WordBits O.Float64) -> True
      O.X64 (O.TreeLeaf O.WordBits O.Float64) -> True
      _ -> False
    plainMove i = case (siOpcode i, siDefs i, siUses i) of
      (O.X64 O.Move, [OV d (Any GPR)], [OV src (Any GPR)]) -> Just (d, src)
      _ -> Nothing
    pinned = S.fromList (sfParams fn) `S.union` S.fromList
      [v | I i <- sfBody fn, OV v c <- siDefs i ++ siUses i, c /= Any GPR]
    sources = M.fromListWith (++) ([(d, [Just src]) | I i <- sfBody fn, Just (d, src) <- [plainMove i]]
      ++ [(v, [Nothing]) | I i <- sfBody fn, Nothing <- [plainMove i], OV v _ <- siDefs i])
    floatRead = S.fromList [v | I i <- sfBody fn, floatContext (siOpcode i), OV v _ <- siUses i]
    carried have =
      let wanted = floatRead `S.union` S.fromList [src | I i <- sfBody fn, Just (d, src) <- [plainMove i], S.member d have]
          more = S.fromList [v | (v, from) <- M.toList sources, S.notMember v pinned, S.member v wanted,
                                 all (/= Nothing) from,
                                 or [S.member src have | Just src <- from] || onlyFloatReads v]
          next = have `S.union` more
       in if next == have then have else carried next
    readCounts = M.fromListWith (\(a, b) (c, d) -> (a + c, b + d)) [(v, (1 :: Int, if floatContext (siOpcode i) then 1 else 0 :: Int)) | I i <- sfBody fn, OV v _ <- siUses i]
    onlyFloatReads v = case M.lookup v readCounts of
      Just (every, floating) -> floating >= 2 && every == floating
      Nothing -> False
    literals = S.fromList [v | I i <- sfBody fn, O.X64 O.Literal <- [siOpcode i], [OV v (Any GPR)] <- [siDefs i],
                               S.notMember v pinned, everyFloat v]
    everyFloat v = case M.lookup v readCounts of
      Just (every, floating) -> floating >= 1 && every == floating
      Nothing -> False
    loads = S.fromList [v | I i <- sfBody fn, O.X64 O.LoadField <- [siOpcode i], [OV v (Any GPR)] <- [siDefs i],
                            S.notMember v pinned, everyFloat v]
    floats = carried (produced `S.union` literals `S.union` loads `S.union` hoisted)
    start = 1 + maximum (0 : [n | I i <- sfBody fn, OV (VReg n) _ <- siDefs i ++ siUses i])
    fresh :: RegClass -> State (Int, M.Map Integer Operand) Operand
    fresh cls = do (n, m) <- get; put (n + 1, m); pure (OV (VReg n) (Any cls))
    slotOf :: Integer -> State (Int, M.Map Integer Operand) (Maybe Operand)
    slotOf n = gets (M.lookup n . snd)
    setSlot :: Integer -> Operand -> State (Int, M.Map Integer Operand) ()
    setSlot n o = modify (\(k, m) -> (k, M.insert n o m))
    treeStep i = case (siOpcode i, siDefs i, siUses i) of
      (O.X64 (O.TreeLeaf O.WordBits O.Float64), [], [OV v _, OI n]) -> do
        (moves, o) <- asFloat (OV v (Any GPR))
        setSlot n o
        pure (Just moves)
      (O.X64 (O.TreeNode O.Float64 op), [], [OI n]) -> do
        b <- slotOf (n + 1)
        a <- slotOf n
        case (b, if op == FSqrt then maybe b Just a else a) of
          (Just b', Just a') -> do
            t <- fresh FPR
            setSlot n t
            pure (Just [I (plain (O.X64 (O.FloatBinary O.FloatRegisters O.Float64 op)) [t] [a', b'])])
          _ -> unset n
      (O.X64 (O.TreeOutput O.WordBits O.Float64), [d], [OI n]) -> slotOf n >>= \case
        Just o -> clear >> pure (Just [I (plain (O.X64 O.FloatMove) [def d] [o])])
        Nothing -> unset n
      (O.X64 (O.TreeCompare O.Float64 c), [d], []) -> do
        (x, y) <- both
        clear
        pure (Just [I ((plain (O.X64 (O.FloatCompare O.FloatRegisters O.Float64 c)) [d] [x, y]) {siFlags = FlagsDef})])
      (O.X64 (O.TreeTest O.Float64 c), [], []) -> do
        (x, y) <- both
        clear
        pure (Just [I ((plain (O.X64 (O.FloatTest O.FloatRegisters O.Float64)) [] (if c `elem` [Gt, Ge] then [x, y] else [y, x])) {siFlags = FlagsDef})])
      _ -> pure Nothing
    unset n = error ("X64 float pool: a tree reads slot " ++ show n ++ " before it is written")
    both = do
      a <- slotOf 0
      b <- slotOf 1
      case (a, b) of
        (Just x, Just y) -> pure (x, y)
        (Nothing, _) -> unset 0
        _ -> unset 1
    clear :: State (Int, M.Map Integer Operand) ()
    clear = modify (\(k, _) -> (k, M.empty))
    forwardOutputs (I a : I b : rest)
      | O.X64 O.FloatMove <- siOpcode b, [d@(OV _ (Any FPR))] <- siDefs b, [OV t (Any FPR)] <- siUses b,
        [OV t' (Any FPR)] <- siDefs a, t == t', unVReg t >= start, onlyUse t
        = forwardOutputs (I a {siDefs = [d]} : rest)
    forwardOutputs (x : rest) = x : forwardOutputs rest
    forwardOutputs [] = []
    unVReg (VReg n) = n
    onlyUse t = M.findWithDefault (0 :: Int) t tempUses == 1
    tempUses = M.fromListWith (+) [(v, 1) | I i <- evalState (concat <$> mapM item (sfBody fn)) (start, M.empty), OV v _ <- siUses i]
    fp v = OV v (Any FPR)
    asFloat o@(OV v _) | S.member v floats = pure ([], fp v)
                       | otherwise = do t <- fresh FPR; pure ([I (plain (O.X64 O.FloatMove) [t] [o])], t)
    asFloat o = pure ([], o)
    asWord o@(OV v constraint) | S.member v floats = do
      t <- fresh GPR
      let use = case t of OV w _ -> OV w constraint; _ -> error "X64 float pool: invalid fresh operand"
      pure ([I (plain (O.X64 O.FloatMove) [t] [fp v])], use)
                               | otherwise = pure ([], o)
    asWord o = pure ([], o)
    def (OV v _) | S.member v floats = fp v
    def o = o
    item (ILabel l) = pure [ILabel l]
    item (I i) = treeStep i >>= \case
      Just out -> pure out
      Nothing -> plainItem i
    plainItem i = case siOpcode i of
      O.X64 O.Literal | [OV v _] <- siDefs i, S.member v floats ->
        pure [I i {siOpcode = O.X64 O.FloatLiteral, siDefs = map def (siDefs i)}]
      O.X64 O.LoadField | [OV v _] <- siDefs i, S.member v floats ->
        pure [I i {siDefs = map def (siDefs i)}]
      O.X64 O.StoreField | [base, OV v _, n] <- siUses i, S.member v floats -> do
        (moves, base') <- asWord base
        pure (moves ++ [I i {siUses = [base', fp v, n]}])
      O.X64 (O.FloatBinary O.WordBits O.Float64 op) -> pooled i (O.FloatBinary O.FloatRegisters O.Float64 op) True
      O.X64 (O.FloatCompare O.WordBits O.Float64 c) -> pooled i (O.FloatCompare O.FloatRegisters O.Float64 c) False
      O.X64 (O.FloatTest O.WordBits O.Float64) -> pooled i (O.FloatTest O.FloatRegisters O.Float64) False
      O.X64 (O.IntToFloat O.WordBits) | [OV v _] <- siDefs i, S.member v floats ->
        pure [I i {siOpcode = O.X64 (O.IntToFloat O.FloatRegisters), siDefs = map def (siDefs i)}]
      O.X64 (O.TreeOutput O.WordBits O.Float64) | [OV v _] <- siDefs i, S.member v floats ->
        pure [I i {siOpcode = O.X64 (O.TreeOutput O.FloatRegisters O.Float64), siDefs = map def (siDefs i)}]
      O.X64 (O.TreeLeaf O.WordBits O.Float64) | OV v _ : rest <- siUses i, S.member v floats ->
        pure [I i {siOpcode = O.X64 (O.TreeLeaf O.FloatRegisters O.Float64), siUses = fp v : rest}]
      O.X64 O.Move | Just (d, src) <- plainMove i, S.member d floats ->
        pure [I i {siOpcode = O.X64 O.FloatMove, siDefs = [fp d], siUses = [if S.member src floats then fp src else OV src (Any GPR)]}]
      O.X64 O.Move | Just (d, src) <- plainMove i, S.member src floats ->
        pure [I i {siOpcode = O.X64 O.FloatMove, siDefs = [OV d (Any GPR)], siUses = [fp src]}]
      _ -> do
        args <- mapM asWord (siUses i)
        pure (concatMap fst args ++ [I i {siUses = map snd args}])
    pooled i op floating = do
      args <- mapM asFloat (siUses i)
      pure (concatMap fst args ++ [I i {siOpcode = O.X64 op, siDefs = if floating then map def (siDefs i) else siDefs i, siUses = map snd args}])

hoistFloatParams :: (O.Opcode -> Bool) -> SFn -> (SFn, S.Set VReg)
hoistFloatParams floatContext fn
  | null plans = (fn, S.empty)
  | otherwise = (fn {sfBody = rewritten}, S.fromList [t | (_, moves) <- plans, (_, t) <- moves])
  where
    items = sfBody fn
    n = length items
    arr = M.fromList (zip [0 :: Int ..] items)
    labelAt = M.fromList [(l, k) | (k, ILabel l) <- zip [0 ..] items]
    params = S.fromList (sfParams fn) `S.difference` S.fromList [v | I i <- items, OV v _ <- siDefs i]
    targets i = case siControl i of
      JumpTo l -> [l]
      CondTo ls -> ls
      _ -> []
    falls i = case siControl i of
      Next -> True
      CondTo _ -> True
      _ -> False
    succs k = case M.lookup k arr of
      Just (ILabel _) -> [k + 1 | k + 1 < n]
      Just (I i) -> [k + 1 | falls i, k + 1 < n] ++ [t | l <- targets i, Just t <- [M.lookup l labelAt]]
      Nothing -> []
    outside h = go S.empty [0 | h /= 0]
      where go seen [] = seen
            go seen (k : ks) | S.member k seen || k == h = go seen ks
                             | otherwise = go (S.insert k seen) (succs k ++ ks)
    loops = [ (h, j) | (j, I i) <- zip [0 ..] items, l <- targets i, Just h <- [M.lookup l labelAt], h <= j,
                       null [() | k <- [h .. j], Just (I c) <- [M.lookup k arr], clobbersFloats c] ]
    clobbersFloats c = not (all callPreserves (siCalls c)) || any (`elem` floatPoolRegs) (siClobbers c)
    floatReads k = case M.lookup k arr of
      Just (I i) | floatContext (siOpcode i) -> [v | OV v _ <- siUses i, S.member v params]
      _ -> []
    start0 = 1 + maximum (0 : [m | I i <- items, OV (VReg m) _ <- siDefs i ++ siUses i] ++ [m | VReg m <- sfParams fn])
    candidates = M.toList (M.fromListWith S.union
      [ (h, S.fromList vs) | (h, j) <- loops, let vs = concatMap floatReads [h .. j], not (null vs) ])
    plans = assign start0 [ (h, out, S.toList vs) | (h, vs) <- candidates, h > 0, let out = outside h, entryOk h out ]
    assign _ [] = []
    assign next ((h, out, vs) : rest) =
      let moves = zip vs (map VReg [next ..])
       in (h, moves) : assign (next + length vs) rest
    entryOk h out =
      S.member (h - 1) out
        && (case M.lookup (h - 1) arr of Just (I i) -> falls i; Just (ILabel _) -> True; Nothing -> False)
        && null [ () | k <- S.toList out, k /= h - 1, h `elem` succs k ]
    planFor = [ (h, out, M.fromList moves) | (h, moves) <- plans, let out = outside h ]
    rewritten = concat [ before k ++ [rewrite k it] | (k, it) <- zip [0 ..] items ]
    before k = [ I (plain (O.X64 O.Move) [OV t (Any GPR)] [OV p (Any GPR)]) | (h, moves) <- plans, h == k, (p, t) <- moves ]
    rewrite k (I i) | floatContext (siOpcode i) =
      I i {siUses = [ case o of
                        OV v c | Just t <- dominating k v -> OV t c
                        _ -> o
                    | o <- siUses i ]}
    rewrite _ it = it
    dominating k v = case [ t | (_, out, m) <- planFor, S.notMember k out, Just t <- [M.lookup v m] ] of
      (t : _) -> Just t
      [] -> Nothing

emitFnX64 :: X64Config -> Fn -> Either String NativeFn
emitFnX64 cfg = emitFnX64WithSymbols (publicSymbols (cfgExports cfg)) cfg

emitFnX64WithSymbols :: SymbolPolicy -> X64Config -> Fn -> Either String NativeFn
emitFnX64WithSymbols symbols cfg fn = do
  (sel0, managed, nulls, strs, bigs) <- select cfg fn
  let pooled = if polProfile (cfgPolicy cfg) == QosApp || not (tuneFpPool (cfgTune cfg)) then sel0 else floatPool sel0
      fpValues = S.fromList [v | I i <- sfBody pooled, OV v (Any FPR) <- siDefs i ++ siUses i]
      (sel, entrySlots)
        | cfgFrames cfg = (pooled {sfBody = [case it of I i -> I (Protocol.keepingEntryWith (tuneSplit (cfgTune cfg)) Calling.X86_64 i); _ -> it | it <- sfBody pooled]}, [])
        | otherwise = forwardEntry (cfgForwardParams cfg) (tuneEntryArgs (cfgTune cfg)) argRegs fn pooled
  checkForms (fnName fn) (sfBody sel)
  either (Left . ("compiler error: " ++)) Right (checkFn x64RegisterFile sel)
  let ac = allocConfig (cfgFrames cfg && tuneSplit (cfgTune cfg)) (if cfgSelfLoops cfg then Just (CodeSymbol (functionSymbol (fnName fn))) else Nothing) (S.difference managed fpValues)
  alloc <- either (Left . ("compiler error: " ++)) Right (allocateFn ac sel)
  either (Left . ("compiler error: " ++)) Right (checkAllocation ac (fnName fn) (alBody alloc))
  let saves = savedObjs (alSaved alloc)
      objs = saves ++ alSlots alloc ++ entrySlots
      ordinary = layout 16 16 objs
      large = polStackCheck (cfgPolicy cfg) /= StackStatic && lyBytes ordinary > frameCeiling
      ly = if large then layout 24 16 objs else ordinary
      (shallow, shallowBody) = shallowEntry (polStackCheck (cfgPolicy cfg)) (lyBytes ly) (alBody alloc)
      allocatedBody = if cfgFrames cfg then keepLive shallowBody else shallowBody
  when (not large && lyBytes ly > frameCeiling) $ Left ("a frame of " ++ show (lyBytes ly) ++ " bytes exceeds the " ++ show frameCeiling ++ "-byte ceiling (half the runtime's stack headroom)")
  let name = fnName fn
      sym = gsym (cfgHart cfg) (functionSymbol name)
      saveOff o = show (M.findWithDefault (error "X64: a saved register without an offset") (foRef o) (lyOffset ly)) ++ "(%rbp)"
      saveLines = ["movq %" ++ p ++ ", " ++ saveOff o | o <- saves, SavedRegister p <- [foKind o]]
      restores = ["movq " ++ saveOff o ++ ", %" ++ p | o <- saves, SavedRegister p <- [foKind o]]
      saveItem = I (plain (O.X64 O.Save) [] [])
      wrapped = if tuneShrinkWrap (cfgTune cfg) && not large then shrinkWrap False (alSaved alloc) allocatedBody else Nothing
      body = I ((plain (O.X64 O.Enter) [] []) {siImplicitDefs = map r (["rsp", "rbp"] ++ [p | large,p <- ["rax","r11"]])})
        : case wrapped of
            Nothing -> [saveItem | not (null saves)] ++ allocatedBody
            Just items -> concatMap (\it -> case it of I s | siOpcode s == O.Common O.SavesHere -> [saveItem]; _ -> [it]) items
      reserve = if large then reserveFrame (cfgHart cfg) name (toInteger (lyBytes ly)) (length (sfParams sel)) else []
      refills = planBumpRefills 2 body
      refillCode = concat
        [[local (cfgHart cfg) name label ++ ":", "    movq $"++show raw++", %r11",
          "    call "++Call.runtimeName Call.AllocSaveEntry,
          "    movq %r11, %"++d, "    ret"] | ((d,raw),label)<-M.toList refills]
      renderOne = renderItem cfg ly large name saveLines restores refills
      reserveToks = [TIns (length (filter isAsmInstruction reserve)) FNext False 1 | large]
      rendered = weighTicks (polTickWeight (cfgPolicy cfg)) reserveToks renderOne (boundsTokOf 4 refills) body
      report = analyse (reserveToks ++ concatMap (uncurry (boundsTokOf 4 refills)) rendered)
      header = ["# fn " ++ name ++ " (arity " ++ show (length (sfParams sel)) ++ ") typed-ir x64 frame=" ++ show (lyBytes ly)
                  ++ (if large then " reserve=yes" else "")
                  ++ (if shallow then " shallow=yes" else " shallow=no") ++ (if null entrySlots then "" else " forward=yes") ++ (if wrapped == Nothing then "" else " wrapped=yes") ++ " saved=" ++ (case alSaved alloc of [] -> "none"; ps -> intercalate "," [p | Phys p <- ps]) ++ " " ++ statsLine (alStats alloc)]
        ++ visibilityLines (x64Format (cfgHart cfg)) (if x64Format (cfgHart cfg)==MachO then WeakDefinitionDirective else WeakDirective) (visibilityFor (cfgWeak cfg) symbols name) sym ++ [sym ++ ":"]
  checkForms name body
  let stack = Stack.selectedFrame Stack.StackReturnAddress ly (CodeSymbol (functionSymbol name))
        (["interposable-entry:"++functionSymbol name | visibilityFor (cfgWeak cfg) symbols name == WeakSymbol]
          ++ ["segmented-stack-reservation" | large] ++ ["darwin-tlv-boundary" | cfgHart cfg == HartTlvMachO]) body
  pure (NativeFn name (header ++ map (\s -> if last s==':' then s else "    "++s) reserve ++ concatMap snd rendered ++ refillCode ++ keepingWrappers (cfgHart cfg) name allocatedBody ++ floatLiterals (cfgHart cfg) name allocatedBody ++ [reportLine name report, ""]) report stack (S.toList nulls) (S.toList strs) [] (S.toList bigs) (usesTick allocatedBody) (usesBump allocatedBody))
