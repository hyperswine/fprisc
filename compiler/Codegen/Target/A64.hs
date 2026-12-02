{-# LANGUAGE LambdaCase #-}
-- Codegen.Target.A64: direct AArch64 selection from the typed IR, for the
-- M1 scalar subset under the hosted Base profile
-- (docs/2026-10-20-TYPED-NATIVE-IR-PLAN.md M2; the ABI facts are the M0
-- register's, docs/2026-10-21-NATIVE-IR-CONTRACTS.md; the sequences were
-- first those of the retired slot generator,
-- docs/2026-10-19-REGISTER-ALLOCATION.md 1.2/3.2).
module Codegen.Target.A64
  ( A64Config (..), ObjectFormat (..), HartAccess (..), NativeFn (..),
    a64InterfaceRev, a64HostedInterfaceRev, a64SelectionRev, emitFnA64, emitFnA64WithSymbols, a64RegisterFile, mangleName, functionSymbol,
    allocConfig, fuelSaveWrapper, allocSaveWrapper, stackGrowWrapper,
    renderItem,
  ) where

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
import qualified Codegen.Opcode as O
import qualified Codegen.Opcode.A64 as A
import Codegen.Target.A64.Forms (checkForms)
import Codegen.Target.A64.Render
import Codegen.Target.Common
import Codegen.Target.Select
import Codegen.Selected hiding (plain)
import Codegen.Annotation (checkSaveGroups)
import Control.Monad (forM_, unless, when)
import Control.Monad.State.Strict hiding (fix)
import Data.Bits ((.&.))
import Data.List (intercalate, isInfixOf, stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Maybe (isJust)

-- Preserve existing module contract identities across translator retirement.
-- This ABI tag was formerly owned by the translator; cache/selection policy
-- changes have their own version and must not invalidate compatible modules.
a64InterfaceRev :: Int
a64InterfaceRev = 15

-- Hosted context now preserves d8..d15; old hosts must refuse new modules.
a64HostedInterfaceRev :: Int
a64HostedInterfaceRev = 16

-- bump when the selection, placement, layout or rendering changes what is
-- emitted (a unit-cache and run-cache identity component)
a64SelectionRev :: Int
a64SelectionRev = 37 -- G11: guarded OArithFits+OArithU reuse, immediate OArithFits and OBit (36: OBitVal)

-- ---- registers ---------------------------------------------------------

x :: Int -> Phys
x n = Phys ("x" ++ show n)

a64RegisterFile :: RegisterFile
a64RegisterFile = RegisterFile classOf reserved
  where
    -- the allocator asks for every operand: a digit fold, not `read`
    -- (the same answer for every name, leading zeros included)
    classOf (Phys r) = case r of
      'x' : d | below 31 d -> Just GPR
      'd' : d | below 32 d -> Just FPR
      "sp" -> Just GPR
      _ -> Nothing
    below limit d = not (null d) && all (\c -> c >= '0' && c <= '9') d
      && foldl (\n c -> n * 10 + (fromEnum c - fromEnum '0')) 0 d < (limit :: Int)
    reserved = [Phys "sp", x 16, x 17, x 18, x 27, x 28, x 29, x 30]

-- M3 allocation (Codegen.Allocate): the budget is x19..x26, the registers
-- the context switch preserves (docs/2026-10-19-REGISTER-ALLOCATION.md 3.3;
-- x27 is the fuel counter and x28 the hart register, both the hart
-- thread's and never a value's: docs/2026-11-10-REGISTER-FUEL.md); the
-- caller-saved pool is what no expansion reserves for itself across an
-- instruction; x13..x15 are never allocated: they reload spilled operands
-- and break copy cycles.
calleeBudget, callerPool, allocScratch :: [Phys]
calleeBudget = map x [19 .. 26]
callerPool = map x ([9 .. 12] ++ [8, 7 .. 0])
allocScratch = map x [13, 14, 15]

-- ---- instruction builders (A64 forms the renderer prints) ---------------

plain :: O.Opcode -> [Operand] -> [Operand] -> SInstr
plain = plainOpcode

-- rd <- rs
mov :: VReg -> VReg -> SInstr
mov d s = plain (O.A64 A.Move) [any' d] [any' s]

-- rd <- immediate (movz/movk chain)
li :: VReg -> Integer -> SInstr
li d n = plain (O.A64 A.Literal) [any' d] [OI n]

-- rd <- &symbol
la :: VReg -> AddressSymbol -> SInstr
la d s = plain (O.A64 A.Address) [any' d] [OAddr s]

rrr :: A.Opcode -> VReg -> VReg -> VReg -> SInstr
rrr op d a b = plain (O.A64 op) [any' d] [any' a, any' b]

-- rd <- rs op #imm (lsl, asr, orri, andi, eori, sbfx)
rri :: A.Opcode -> VReg -> VReg -> Integer -> SInstr
rri op d s n = plain (O.A64 op) [any' d] [any' s, OI n]

-- rd <- sign-extended word at [rs, #off]
ldrsw :: VReg -> VReg -> Integer -> SInstr
ldrsw d s off = plain (O.A64 A.LoadSigned32) [any' d] [any' s, OI off]

cmp :: VReg -> VReg -> SInstr
cmp a b = (plain (O.A64 A.Compare) [] [any' a, any' b]) {siFlags = FlagsDef}

cmpi :: VReg -> Integer -> SInstr
cmpi a n = (plain (O.A64 A.CompareImmediate) [] [any' a, OI n]) {siFlags = FlagsDef}

cset :: O.Condition -> VReg -> SInstr
cset cond d = (plain (O.A64 (A.Set cond)) [any' d] []) {siFlags = FlagsUse}

bcond :: O.Condition -> Label -> SInstr
bcond cond l = (plain (O.A64 (A.Branch cond)) [] [OL l]) {siFlags = FlagsUse, siControl = CondTo [l]}

cbz, cbnz :: VReg -> Label -> SInstr
cbz r l = (plain (O.A64 A.BranchZero) [] [any' r, OL l]) {siControl = CondTo [l]}
cbnz r l = (plain (O.A64 A.BranchNonzero) [] [any' r, OL l]) {siControl = CondTo [l]}

jump :: Label -> SInstr
jump l = (plain (O.A64 A.Jump) [] [OL l]) {siControl = JumpTo l}

-- Direct calls use the checked entry convention for argument staging,
-- result placement, clobbers and fuel/runtime accounting. Runtime C entries
-- cannot acquire the private wide-argument cells of generated FP-RISC entries.
call :: CodeSymbol -> CallConvention -> [VReg] -> Maybe VReg -> Se ()
call sym convention args res = do
  stageCells convention args
  selected <- either refuse pure (Calling.selectTransfer Calling.AArch64 convention
    (maybe DiscardResult (const WordResult) res) sym args res
    ((plain (O.A64 A.Call) [] []) {siFlags=FlagsDef}))
  emitI selected

-- A private product call answers in the declared result register bank.
callProduct :: CodeSymbol -> CallConvention -> [VReg] -> [VReg] -> Se ()
callProduct sym convention args results = do
  stageCells convention args
  selected <- either refuse pure (Calling.selectProductTransfer Calling.AArch64 convention sym args results
    ((plain (O.A64 A.Call) [] []) {siFlags=FlagsDef}))
  emitI selected

-- a call into a noreturn runtime trap: it ends the path (Calling.NeverReturns)
trapCall :: String -> Se ()
trapCall s = do
  selected <- either refuse pure (Calling.selectTransfer Calling.AArch64 Calling.RuntimeCall NeverReturns (CodeSymbol s) [] Nothing
    ((plain (O.A64 A.Call) [] []) {siFlags=FlagsDef}))
  emitI selected

-- The checked-arithmetic slow path: the fast path already saw the overflow
-- (or the zero divisor), so the C primitive, given the original operands,
-- traps with the language's text and never returns.
trapPrim :: String -> [VReg] -> Se ()
trapPrim s args = do
  selected <- either refuse pure (Calling.selectTransfer Calling.AArch64 Calling.RuntimeCall NeverReturns (CodeSymbol s) args Nothing
    ((plain (O.A64 A.Call) [] []) {siFlags=FlagsDef}))
  emitI selected

-- Place every product word before the epilogue.
retProduct :: [VReg] -> Se ()
retProduct values = do
  places <- either refuse pure (Calling.resultPlaces Calling.AArch64 (FprCall NoFuel) (ProductResult (length values)))
  emitI ((plain (O.A64 A.Ret) [] (zipWith fix values places))
    {siImplicitDefs = [x 9, x 29, x 30, Phys "sp"], siControl = Return})

-- the return: x0 <- the value, then the epilogue
ret :: VReg -> SInstr
ret v = (plain (O.A64 A.Ret) [] [fix v (x 0)]) {siImplicitDefs = [x 9, x 29, x 30, Phys "sp"], siControl = Return}

tailJump :: CodeSymbol -> CallConvention -> [VReg] -> Se ()
tailJump sym convention args = do
  stageCells convention args
  selected <- either refuse pure (Calling.selectTransfer Calling.AArch64 convention TailTransfer sym args Nothing
    ((plain (O.Common O.TailJump) [] []) {siImplicitDefs=[x 9,x 29,x 30,Phys "sp"]}))
  emitI selected

-- All values have been evaluated before staging. No call separates these
-- stores from the transfer, so the callee copies them before its entry calls.
stageCells :: CallConvention -> [VReg] -> Se ()
stageCells convention args = do
  staged <- either refuse pure (Calling.stagedArguments Calling.AArch64 convention args)
  forM_ [(j,v) | (Calling.HartArgument j,v)<-staged] $ \(j,v) ->
    emitI ((plain (O.Common O.StoreSpill) [] [any' v,OI (toInteger j)]) {siImplicitDefs=[x 9,x 16,x 17]})

-- the arrival of parameter 9+j: cell j into the parameter's register
loadSpill :: VReg -> Int -> SInstr
loadSpill v j = (plain (O.Common O.LoadSpill) [OV v (Any GPR)] [OI (fromIntegral j)]) {siImplicitDefs = [x 9, x 16, x 17]}

entrySeq :: Protocol.EntryChecks -> Label -> SInstr
entrySeq checks base=Protocol.selectProtocol Calling.AArch64
  ((plain (O.Common (Protocol.entryOpcode checks)) [] []) {siAnnotation=EntryLabels base})

-- ---- selection ---------------------------------------------------------

data A64Imms = A64Imms
  { aiAddSub :: M.Map VId Integer,
    aiBit :: M.Map VId Integer,
    aiImmOnly :: S.Set VId
  }

computeA64Imms :: Fn -> A64Imms
computeA64Imms fn = A64Imms immediates bitImms immediateOnly
  where
    -- constants (0..4095) an add or subtract can take as an immediate,
    -- and valid A64 bitmask immediates (2^k - 1 or 2^k) for band/bor/bxor,
    -- function-wide; those used only that way are never made
    immediates = M.fromList [(v, n) | blk <- fnBlocks fn, Instr (Just (v, _)) (OConstInt n) <- bInstrs blk, n >= 0, n < 4096]
    a64Bitmask n = n > 0 && n < 2 ^ (62 :: Int) && ((n .&. (n + 1)) == 0 || (n .&. (n - 1)) == 0)
    bitImms = M.fromList [(v, n) | blk <- fnBlocks fn, Instr (Just (v, _)) (OConstInt n) <- bInstrs blk, a64Bitmask n]
    termSet = S.fromList [u | blk <- fnBlocks fn, u <- termUses (bTerm blk)]
    allOps = [o | blk <- fnBlocks fn, Instr _ o <- bInstrs blk]
    -- (the other operand stays a register: `c + c` keeps c's register)
    immUse v o = case o of
      OTag _ -> True
      OArith x' a b | x' `elem` [Add, Sub], M.member v immediates -> (b == v && a /= v) || (x' == Add && a == v && M.notMember b immediates)
      OArithFits x' a b | x' `elem` [Add, Sub], M.member v immediates -> (b == v && a /= v) || (x' == Add && a == v && M.notMember b immediates)
      OArithU x' a b | x' `elem` [Add, Sub], M.member v immediates -> (b == v && a /= v) || (x' == Add && a == v && M.notMember b immediates)
      OBit _ a b | M.member v bitImms -> (b == v && a /= v) || (a == v && M.notMember b bitImms)
      _ -> False
    immediateOnly = S.fromList
      [ v
      | v <- S.toList (M.keysSet immediates `S.union` M.keysSet bitImms),
        S.notMember v termSet,
        let users = [o | o <- allOps, v `elem` opUses o],
        not (null users),
        all (immUse v) users
      ]

select :: A64Config -> Fn -> Either String (SFn, S.Set VReg, S.Set (Int, Int), S.Set String, S.Set Integer)
select cfg fn =
  let imms = computeA64Imms fn
   in runSelect "a64" (cfgPolicy cfg) fn $ \facts following ->
        mapM_ (\(b, next) -> selectBlock cfg fn facts imms next b) following

selectBlock :: A64Config -> Fn -> SelectFacts -> A64Imms -> Maybe BId -> Block -> Se ()
selectBlock cfg fn facts imms next b = do
  emitL (blockLabel (bId b))
  rest <- checkBlockEntry (cfgPolicy cfg) (bId b == fnEntry fn) entrySeq b
  let consts = sfConsts facts
      tagSrc = sfTagSrc facts
      tagOnlyConsts = sfTagOnlyConsts facts
      lazyTags = sfLazyTags facts
      immediates = aiAddSub imms
      bitImms = aiBit imms
      immediateOnly = aiImmOnly imms
      reusedFits = sfReusedFits facts
      reusedArith = sfReusedArith facts
      useCount v = M.findWithDefault 0 v (sfUses facts)
      run (Instr d (OCallProduct c as) : following) = do
        (results, more) <- either refuse pure (productCallResults c d following)
        callProduct (calleeCodeSymbol c) (Calling.calleeCall (cfgPolicy cfg) c) (map vreg as) (map vreg results)
        run more
      run (Instr (Just (v, _)) (OConstInt _) : more) | S.member v immediateOnly = run more
      run (Instr (Just (v, _)) (OTag _) : more) | S.member v lazyTags = run more
      run (Instr (Just (v, _)) (OConstInt _) : more) | S.member v tagOnlyConsts = run more
      run (Instr (Just (v, _)) (OArithU {}) : more) | S.member v reusedArith = run more
      run (i : more) = selectInstrK cfg immediates bitImms (SmallInts consts tagSrc lazyTags) i >> run more
      run [] = pure ()
      -- a comparison whose only use is this block's branch: compare and
      -- branch on the flags (no cset, no cbz)
      fused = case (reverse rest, bTerm b) of
        (Instr (Just (p, _)) op : _, TCondBr p' t as e bs)
          | p == p', useCount p == 1, fusable op (null as && null bs) -> Just (op, t, as, e, bs)
        _ -> Nothing
      -- a comparison leaves its answer in the flags, which the edge moves
      -- keep; the tag tests branch to the else block mid-test, so they fuse
      -- only when that edge carries nothing
      fusable op bare = case op of
        OCmp {} -> True
        OI64Cmp {} -> True
        ONot {} -> True
        ORegionRoom {} -> True
        OCmpVal _ a b' -> isJust (M.lookup a tagSrc) && isJust (M.lookup b' tagSrc)
        OEqVal _ a b' -> isJust (M.lookup a tagSrc) || isJust (M.lookup b' tagSrc)
        OVariantTest {} -> bare
        OTagTest {} -> bare
        OArithFits {} -> bare
        _ -> False
      -- a small constant this block makes for the comparison alone: an
      -- immediate operand, and no register
      immediateOf y = case [n | Instr (Just (v, _)) (OConstInt n) <- rest, v == y] of
        [n] | n >= 0, n < 4096, useCount y == 1 -> Just n
        _ -> Nothing
  case fused of
    Just (op, t, as, e, bs) -> do
      let -- branch to t when the condition holds, to e otherwise, falling
          -- through to whichever comes next
          branch c c' = condBranchWith mov jump (sfBlockParams facts) next (bcond c) (bcond c') t as e bs
          cmpConstA64 v n
            | n >= 0 && n < 4096 = emitI (cmpi v n)
            | otherwise = do want <- freshV False; emitI (li want n); emitI (cmp v want)
          rawVF u = case M.lookup u consts of
            Just n -> do tmp <- freshV False; emitI (li tmp n); pure tmp
            Nothing -> pure (vreg u)
          taggedVF v = case M.lookup v tagSrc of
            Just u | S.member v lazyTags -> case M.lookup u consts of
              Just n -> do tmp <- freshV False; emitI (li tmp (2 * n + 1)); pure tmp
              Nothing -> do
                sh <- freshV False; tmp <- freshV False
                emitI (rri A.ShiftLeftImmediate sh (vreg u) 1)
                emitI (rri A.OrImmediate tmp sh 1)
                pure tmp
            _ -> pure (vreg v)
      case op of
        OCmp o x' y -> do
          let imm = immediateOf y
              dropped = [i | Just _ <- [imm], i@(Instr (Just (v, _)) (OConstInt _)) <- rest, v == y]
          run (filter (`notElem` dropped) (init rest))
          case imm of
            Just n -> emitI (cmpi (vreg x') n)
            Nothing -> emitI (cmp (vreg x') (vreg y))
          branch (cmpCond o) (cmpCond (negateCmpOp o))
        OI64Cmp o x' y -> do
          run (init rest)
          emitI (cmp (vreg x') (vreg y))
          branch (cmpCond o) (cmpCond (negateCmpOp o))
        ONot p' -> do
          run (init rest)
          condBranchWith mov jump (sfBlockParams facts) next (cbz (vreg p')) (cbnz (vreg p')) t as e bs
        ORegionRoom mark -> do
          run (init rest)
          clock <- freshV False
          used <- freshV False
          scaled <- freshV False
          emitI ((plain (O.Common O.LoadSpill) [any' clock] [OI 58]) {siImplicitDefs = [x 9, x 16, x 17]})
          emitI (rrr A.SubtractShifted1 used clock (vreg mark))
          emitI (rri A.ShiftLeftImmediate scaled used 3)
          emitI (cmpi scaled (65536 * 8))
          branch O.UnsignedBelow O.UnsignedAboveEqual
        OCmpVal o a b' | Just ua <- M.lookup a tagSrc, Just ub <- M.lookup b' tagSrc -> do
          run (init rest)
          case (M.lookup ua consts, M.lookup ub consts) of
            (Nothing, Just n) -> cmpConstA64 (vreg ua) n >> branch (cmpCond o) (cmpCond (negateCmpOp o))
            (Just n, Nothing) -> cmpConstA64 (vreg ub) n >> branch (cmpCond (flipCmpOp o)) (cmpCond (negateCmpOp (flipCmpOp o)))
            _ -> do
              xa <- rawVF ua
              xb <- rawVF ub
              emitI (cmp xa xb)
              branch (cmpCond o) (cmpCond (negateCmpOp o))
        OEqVal eq a b' | Just ua <- M.lookup a tagSrc, Just ub <- M.lookup b' tagSrc -> do
          run (init rest)
          case (M.lookup ua consts, M.lookup ub consts) of
            (Nothing, Just n) -> cmpConstA64 (vreg ua) n
            (Just n, Nothing) -> cmpConstA64 (vreg ub) n
            _ -> do
              xa <- rawVF ua
              xb <- rawVF ub
              emitI (cmp xa xb)
          if eq then branch O.Equal O.NotEqual else branch O.NotEqual O.Equal
        OEqVal eq a b' -> do
          run (init rest)
          case (M.lookup a tagSrc >>= \u -> M.lookup u consts, M.lookup b' tagSrc >>= \u -> M.lookup u consts) of
            (Nothing, Just n) -> cmpConstA64 (vreg a) (2 * n + 1)
            (Just n, Nothing) -> cmpConstA64 (vreg b') (2 * n + 1)
            _ -> do
              ta <- taggedVF a
              tb <- taggedVF b'
              emitI (cmp ta tb)
          if eq then branch O.Equal O.NotEqual else branch O.NotEqual O.Equal
        OVariantTest tg c v | Just imm <- immediateNullary tg c -> do
          run (init rest)
          emitI (cmpi (vreg v) imm)
          branch O.Equal O.NotEqual
        OVariantTest tg c v -> do
          run (init rest)
          -- a tagged Int or 010 immediate is no match; else the header word against the pair
          bit <- freshV False
          emitI (rri A.AndImmediate bit (vreg v) 7)
          emitI (cbnz bit (blockLabel e))
          hdr <- freshV False
          want <- freshV False
          emitI (plain (O.A64 A.LoadField) [any' hdr] [any' (vreg v), OI 0])
          emitI (li want (headerWord tg c))
          emitI (cmp hdr want)
          branch O.Equal O.NotEqual
        OTagTest tg c v | Just imm <- immediateNullary tg c -> do
          run (init rest)
          emitI (cmpi (vreg v) imm)
          branch O.Equal O.NotEqual
        -- typeid and variant both in [0, 2^31): the two sign-extended words
        -- compare equal exactly when the one header word does
        OTagTest tg c v | headerFits tg c -> do
          run (init rest)
          bit <- freshV False
          emitI (rri A.AndImmediate bit (vreg v) 7)
          emitI (cbnz bit (blockLabel e))
          hdr <- freshV False
          want <- freshV False
          emitI (plain (O.A64 A.LoadField) [any' hdr] [any' (vreg v), OI 0])
          emitI (li want (headerWord tg c))
          emitI (cmp hdr want)
          branch O.Equal O.NotEqual
        OTagTest tg c v -> do
          run (init rest)
          -- a tagged Int or 010 immediate is no match; then the typeid word, then the variant
          bit <- freshV False
          emitI (rri A.AndImmediate bit (vreg v) 7)
          emitI (cbnz bit (blockLabel e))
          tid <- freshV False
          want <- freshV False
          emitI (ldrsw tid (vreg v) 0)
          emitI (li want (fromIntegral tg))
          emitI (cmp tid want)
          emitI (bcond O.NotEqual (blockLabel e))
          var <- freshV False
          wantv <- freshV False
          emitI (ldrsw var (vreg v) 4)
          emitI (li wantv (fromIntegral c))
          emitI (cmp var wantv)
          branch O.Equal O.NotEqual
        -- a raw-Int copy's fit test: the exact operation, then branch on
        -- the 63-bit fit; a zero divisor or a wide product leaves early
        OArithFits o x' y -> do
          run (init rest)
          dst <- maybe (freshV False) (pure . vreg) (M.lookup (bId b) reusedFits)
          fitsCompare immediates o dst x' y (blockLabel e)
          branch O.Equal O.NotEqual
        _ -> refuse "internal: an unfusable branch condition"
    Nothing -> do
      run rest
      selectTerm cfg fn facts next b

-- Checked arithmetic renders `b.ne slow; ...; b done; slow: <retag, call
-- the C primitive>; done:`.  The primitive traps on the failure the fast
-- path saw, so the slow segment is cold: it moves to the end of the
-- function and jumps back, and the fast path falls through without its
-- `b done`.  Rendered text only: the instructions, the labels and the
-- control flow the tick analysis measured are the same (the fast path one
-- jump shorter, the cold one a jump longer).
coldSlowPaths :: [String] -> [String]
coldSlowPaths ls = let (body, cold) = go ls in body ++ cold
  where
    trim = dropWhile (== ' ')
    isSlow l = let t = trim l in not (null t) && last t == ':' && "_slow" `isInfixOf` t
    go (j : l : rest)
      | Just done <- stripPrefix "b " (trim j), "_done" `isInfixOf` done, isSlow l,
        (segment, after) <- break ((== done ++ ":") . trim) rest, not (null after),
        all (not . isSlow) segment =
          let (body, cold) = go after
           in (body, (l : segment ++ ["    b " ++ done]) ++ cold)
    go (x' : rest) = let (body, cold) = go rest in (x' : body, cold)
    go [] = ([], [])

-- What the exact Int operations may know about an operand (v1.0 §1.2):
-- consts holds every OConstInt; siTag maps a TVal defined as `OTag u` to its
-- raw Int u, which always fits the small range, so it needs no tag test and
-- is never a bignum; siLazy are those tags not materialized at their
-- definition, rebuilt only on a slow path (taggedV).
data SmallInts = SmallInts { siConst :: M.Map VId Integer, siTag :: M.Map VId VId, siLazy :: S.Set VId }

-- OArithFits (Codegen.RawInts): the exact operation on two untagged small
-- Ints, ending in a compare whose Equal means the result is a small Int;
-- a zero divisor, or a product that leaves 64 bits, branches to `no` first
fitsCompare :: M.Map VId Integer -> ArithOp -> VReg -> VId -> VId -> Label -> Se ()
fitsCompare immediates o t a b no = do
  case o of
    Add | a /= b, Just n <- M.lookup b immediates -> emitI (rri A.AddImmediate t (vreg a) n)
    Add | a /= b, Just n <- M.lookup a immediates -> emitI (rri A.AddImmediate t (vreg b) n)
    Sub | a /= b, Just n <- M.lookup b immediates -> emitI (rri A.SubtractImmediate t (vreg a) n)
    Add -> emitI (rrr A.Add t (vreg a) (vreg b))
    Sub -> emitI (rrr A.Subtract t (vreg a) (vreg b))
    Div -> do
      -- the truncated quotient leaves the range exactly when the floored one
      -- does (only the smallest Int by -1), and both never trap in 64 bits
      emitI (cbz (vreg b) no)
      emitI (rrr A.Divide t (vreg a) (vreg b))
    Mul -> do
      wide <- freshL "fitwide"
      ok <- freshL "fitmul"
      emitI (rrr A.Multiply t (vreg a) (vreg b))
      -- both operands within 31 bits: the product is exact; else the
      -- division check (b is not 0 there: a 31-bit operand)
      forM_ [vreg a, vreg b] $ \opnd -> do
        n <- freshV False
        emitI (rri A.SignExtend31 n opnd 0)
        emitI (cmp n opnd)
        emitI (bcond O.NotEqual wide)
      emitI (jump ok)
      emitL wide
      emitI (cbz (vreg b) ok)
      q <- freshV False
      emitI (rrr A.Divide q t (vreg b))
      emitI (cmp q (vreg a))
      emitI (bcond O.NotEqual no)
      emitL ok
  n <- freshV False
  emitI (rri A.SignExtend63 n t 0)
  emitI (cmp n t)

selectInstrK :: A64Config -> M.Map VId Integer -> M.Map VId Integer -> SmallInts -> Instr -> Se ()
selectInstrK cfg immediates bitImms small (Instr d op) = case op of
  OStackCheck -> refuse "internal: a stack check reached selection"
  OSafepoint -> freshL "tick" >>= emitI . entrySeq Protocol.FuelOnly -- an inlined callee's tick mid-block
  OSafepointN n -> freshL "tick" >>= \l -> emitI ((entrySeq Protocol.FuelOnly l) {siOpcode = O.Common O.TickN, siUses = [OI (fromIntegral n)]})
  OSimdPair int e caps a -> simdPair int e (map vreg caps) (vreg a)
  ORvvVlMax -> refuse "a RISC-V vector length on A64"
  ORvvLanes _ _ -> refuse "RISC-V vector lanes on A64"
  ORvvSumLoaded _ -> refuse "a RISC-V vector sum on A64"
  OAddress v -> def (\r -> emitI (mov r (vreg v)))
  OVectorView {} -> refuse "internal: a vector view reached selection unexpanded"
  OIndex a i -> def $ \r -> do
    offset <- freshV False
    emitI (rri A.ShiftLeftImmediate offset (vreg i) 3)
    emitI (rrr A.Add r (vreg a) offset)
  OIndexByte a i -> def (\r -> emitI (rrr A.Add r (vreg a) (vreg i)))
  OLoad _ a n -> def (\r -> emitI (plain (O.A64 A.LoadField) [any' r] [any' (vreg a), OI (fromIntegral n)]))
  OLoadByte a n -> def (\r -> emitI (plain (O.A64 A.LoadByte) [any' r] [any' (vreg a), OI (fromIntegral n)]))
  OStore _ a n v -> emitI (plain (O.A64 A.StoreField) [] [any' (vreg a), any' (vreg v), OI (fromIntegral n)])
  OSetField index obj val -> emitI (plain (O.A64 A.StoreField) [] [any' (vreg obj), any' (vreg val), OI (8 + 8 * fromIntegral index)])
  OConstInt n -> def (\r -> emitI (li r n))
  OHartCell j -> def (\r -> emitI ((plain (O.Common O.LoadSpill) [any' r] [OI (fromIntegral j)]) {siImplicitDefs = [x 9, x 16, x 17]}))
  ORegionRoom mark -> def $ \r -> do
    clock <- freshV False
    used <- freshV False
    scaled <- freshV False
    emitI ((plain (O.Common O.LoadSpill) [any' clock] [OI 58]) {siImplicitDefs = [x 9, x 16, x 17]})
    emitI (rrr A.SubtractShifted1 used clock (vreg mark)) -- the mark is a tagged Int: its value is word >> 1
    emitI (rri A.ShiftLeftImmediate scaled used 3)
    emitI (cmpi scaled (65536 * 8))
    emitI (cset O.UnsignedBelow r)
  OBits n -> def (\r -> emitI (li r n))
  ONullary t v -> def $ \r -> case immediateNullary t v of
    Just imm -> emitI (li r imm)
    Nothing -> nullarySymbol t v >>= emitI . la r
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
      emitI (plain (O.A64 A.StoreField) [] [any' (vreg root), any' (vreg value), OI (8 + 8 * index)])
    emitI (mov rd (vreg root))
  OField index obj -> def $ \rd ->
    emitI (plain (O.A64 A.LoadField) [any' rd] [any' (vreg obj), OI (8 + 8 * fromIntegral index)])
  OStrLen str -> def $ \rd -> do
    tagged <- freshV True
    call (CodeSymbol "fpr_g_strlen_call1") Calling.RuntimeCall [vreg str] (Just tagged)
    emitI (rri A.ShiftRightArithmeticImmediate rd tagged 1)
  OCharAt str index -> def $ \rd -> do
    shifted <- freshV False
    taggedIndex <- freshV True
    taggedResult <- freshV True
    emitI (rri A.ShiftLeftImmediate shifted (vreg index) 1)
    emitI (rri A.OrImmediate taggedIndex shifted 1)
    call (CodeSymbol "fpr_g_charAt_call2") Calling.RuntimeCall [vreg str, taggedIndex] (Just taggedResult)
    emitI (rri A.ShiftRightArithmeticImmediate rd taggedResult 1)
  OSymbol sym -> def (\r -> emitI (la r (ExternalAddress sym))) -- an immutable symbol address
  OFunValue n -> def (\r -> emitI (la r (StaticObject ("fpr_obj_" ++ mangleName n))))
  OApply f as -> def $ \r -> do
    forM_ (f : as) $ \v -> emitI (Protocol.selectProtocol Calling.AArch64 (plain (O.A64 A.Push) [] [any' (vreg v)]))
    emitI (Protocol.selectProtocol Calling.AArch64 (plain (O.A64 A.ApplyN) [fix r (x 0)] [OI (fromIntegral (length as))]))
  OTag v | Just n <- M.lookup v (siConst small) -> def (\r -> emitI (li r (2 * n + 1)))
  OTag v -> def $ \r -> do
    t <- freshV False
    emitI (rri A.ShiftLeftImmediate t (vreg v) 1)
    emitI (rri A.OrImmediate r t 1)
  OUntag v -> def (\r -> emitI (rri A.ShiftRightArithmeticImmediate r (vreg v) 1))
  OSarImm v k -> def (\r -> emitI (rri A.ShiftRightArithmeticImmediate r (vreg v) (toInteger k)))
  OShlImm v k -> def (\r -> emitI (rri A.ShiftLeftImmediate r (vreg v) (toInteger k)))
  OBoolOf p -> def $ \r -> do
    sh <- freshV False
    emitI (rri A.ShiftLeftImmediate sh (vreg p) 8)
    emitI (rri A.AddImmediate r sh 10)
  OTruth v -> def (\r -> emitI (rri A.ShiftRightArithmeticImmediate r (vreg v) 8))
  ONot p -> def (\r -> emitI (rri A.XorImmediate r (vreg p) 1))
  OIsInt v -> def (\r -> emitI (rri A.AndImmediate r (vreg v) 1))
  OTagTest t c v | Just imm <- immediateNullary t c -> def $ \r -> do
    emitI (cmpi (vreg v) imm)
    emitI (cset O.Equal r)
  OTagTest t c v | headerFits t c -> selectInstrK cfg immediates bitImms small (Instr d (OVariantTest t c v))
  OTagTest t c v -> def $ \r -> do
    miss <- freshL "tagno"
    done <- freshL "tagdone"
    bit <- freshV False
    emitI (rri A.AndImmediate bit (vreg v) 7)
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
    emitI (cset O.Equal r)
    emitI (jump done)
    emitL miss
    emitI (li r 0)
    emitL done
  OVariantTest t c v | Just imm <- immediateNullary t c -> def $ \r -> do
    emitI (cmpi (vreg v) imm)
    emitI (cset O.Equal r)
  OVariantTest t c v -> def $ \r -> do
    miss <- freshL "varno"
    done <- freshL "vardone"
    bit <- freshV False
    emitI (rri A.AndImmediate bit (vreg v) 7)
    emitI (cbnz bit miss)
    hdr <- freshV False
    want <- freshV False
    emitI (plain (O.A64 A.LoadField) [any' hdr] [any' (vreg v), OI 0])
    emitI (li want (headerWord t c))
    emitI (cmp hdr want)
    emitI (cset O.Equal r)
    emitI (jump done)
    emitL miss
    emitI (li r 0)
    emitL done
  OVariantOf t v -> def $ \r -> do
    miss <- freshL "vofno"
    done <- freshL "vofdone"
    bit <- freshV False
    emitI (rri A.AndImmediate bit (vreg v) 7)
    emitI (cbnz bit miss)
    tid <- freshV False
    want <- freshV False
    emitI (ldrsw tid (vreg v) 0)
    emitI (li want (fromIntegral t))
    emitI (cmp tid want)
    emitI (bcond O.NotEqual miss)
    emitI (ldrsw r (vreg v) 4)
    emitI (jump done)
    emitL miss
    emitI (li r (-1))
    emitL done
  OKernelArith o a b -> def (\r -> arith True o r (vreg a) (vreg b))
  OArith o a b | o `elem` [Add, Sub], Just n <- M.lookup b immediates -> def (\r -> arithImm o r (vreg a) n)
  OArith Add a b | Just n <- M.lookup a immediates -> def (\r -> arithImm Add r (vreg b) n)
  OArith o a b -> def (\r -> arith False o r (vreg a) (vreg b))
  OArithFits o a b -> def (\r -> do
    no <- freshL "nofit"
    done <- freshL "fitdone"
    t <- freshV False
    fitsCompare immediates o t a b no
    emitI (bcond O.NotEqual no)
    emitI (li r 1)
    emitI (jump done)
    emitL no
    emitI (li r 0)
    emitL done)
  OArithVal o a b | Just ua <- rawOf a, Just ub <- rawOf b -> def (\r -> arithSmall o r (Just ua) (Just ub) a b)
  OArithVal Add a b | Just k <- constOf b -> def (\r -> addConst r (vreg a) (2 * k) a b Add)
  OArithVal Add a b | Just k <- constOf a -> def (\r -> addConst r (vreg b) (2 * k) a b Add)
  OArithVal Sub a b | Just k <- constOf b -> def (\r -> addConst r (vreg a) (negate (2 * k)) a b Sub)
  OArithVal Mul a b | Just k <- constOf b, abs k < 2 ^ (30 :: Int) -> def (\r -> mulConst r (vreg a) k a b)
  OArithVal Mul a b | Just k <- constOf a, abs k < 2 ^ (30 :: Int) -> def (\r -> mulConst r (vreg b) k a b)
  OArithVal o a b | Just ua <- rawOf a -> def (\r -> arithSmall o r (Just ua) Nothing a b)
  OArithVal o a b | Just ub <- rawOf b -> def (\r -> arithSmall o r Nothing (Just ub) a b)
  OArithVal o a b -> def (\r -> arithVal o r (vreg a) (vreg b))
  OArithU o a b | o `elem` [Add, Sub], Just n <- M.lookup b immediates ->
    def (\r -> emitI (rri (if o == Add then A.AddImmediate else A.SubtractImmediate) r (vreg a) n))
  OArithU Add a b | Just n <- M.lookup a immediates -> def (\r -> emitI (rri A.AddImmediate r (vreg b) n))
  OArithU o a b -> def (\r -> case o of
    Add -> emitI (rrr A.Add r (vreg a) (vreg b))
    Sub -> emitI (rrr A.Subtract r (vreg a) (vreg b))
    Mul -> emitI (rrr A.Multiply r (vreg a) (vreg b))
    Div -> floorDiv r (vreg a) (vreg b))
  OBit o a b | a /= b, Just n <- M.lookup b bitImms -> def (\r -> emitI (rri (bitImmA64 o) r (vreg a) n))
  OBit o a b | a /= b, Just n <- M.lookup a bitImms -> def (\r -> emitI (rri (bitImmA64 o) r (vreg b) n))
  OBit o a b -> def (\r -> emitI (rrr (bitA64 o) r (vreg a) (vreg b)))
  OBitVal o a b | Just ua <- rawOf a, Just ub <- rawOf b -> def $ \r -> do
    xa <- rawV ua
    xb <- rawV ub
    t <- freshV False
    sh <- freshV False
    emitI (rrr (bitA64 o) t xa xb)
    emitI (rri A.ShiftLeftImmediate sh t 1)
    emitI (rri A.OrImmediate r sh 1)
  OBitVal o a b | isJust (rawOf a) || isJust (rawOf b) -> def $ \r -> do
    slow <- freshL "bitslow"
    done <- freshL "bitdone"
    bit <- freshV False
    let other = if isJust (rawOf a) then b else a
    emitI (rri A.AndImmediate bit (vreg other) 1)
    emitI (cbz bit slow)
    xo <- freshV False
    emitI (rri A.ShiftRightArithmeticImmediate xo (vreg other) 1)
    let side v = maybe (pure xo) rawV (rawOf v)
    sa <- side a
    sb <- side b
    t <- freshV False
    sh <- freshV False
    emitI (rrr (bitA64 o) t sa sb)
    emitI (rri A.ShiftLeftImmediate sh t 1)
    emitI (rri A.OrImmediate r sh 1)
    emitI (jump done)
    emitL slow
    ta <- taggedV a
    tb <- taggedV b
    call (CodeSymbol ("fpr_g_" ++ bitName o ++ "_call2")) Calling.RuntimeCall [ta, tb] (Just r)
    emitL done
  OBitVal o a b -> def $ \r -> do
    slow <- freshL "bitslow"
    done <- freshL "bitdone"
    bit <- freshV False
    both <- freshV False
    xa <- freshV False
    yb <- freshV False
    t <- freshV False
    sh <- freshV False
    emitI (rrr A.And both (vreg a) (vreg b))
    emitI (rri A.AndImmediate bit both 1)
    emitI (cbz bit slow)
    emitI (rri A.ShiftRightArithmeticImmediate xa (vreg a) 1)
    emitI (rri A.ShiftRightArithmeticImmediate yb (vreg b) 1)
    emitI (rrr (bitA64 o) t xa yb)
    emitI (rri A.ShiftLeftImmediate sh t 1)
    emitI (rri A.OrImmediate r sh 1)
    emitI (jump done)
    emitL slow
    call (CodeSymbol ("fpr_g_" ++ bitName o ++ "_call2")) Calling.RuntimeCall [vreg a, vreg b] (Just r)
    emitL done
  OI64Arith o a b -> def (\r -> emitI (rrr (case o of Add -> A.Add; Sub -> A.Subtract; _ -> A.Multiply) r (vreg a) (vreg b)))
  OI64Bit o a b -> def (\r -> emitI (rrr (case o of BAnd -> A.And; BOr -> A.Or; BXor -> A.Xor) r (vreg a) (vreg b)))
  OI64Cmp o a b -> def $ \r -> do
    emitI (cmp (vreg a) (vreg b))
    emitI (cset (cmpCond o) r)
  OFloatBin o a b -> def (\r -> emitI (rrr (A.FloatBinary O.WordBits O.Float64 o) r (vreg a) (vreg b)))
  OFloatOfInt a -> def (\r -> emitI (plain (O.A64 A.IntToFloat) [any' r] [any' (vreg a)]))
  OFloatCmp o a b -> def (\r -> emitI ((rrr (A.FloatCompare O.WordBits O.Float64 o) r (vreg a) (vreg b)) {siFlags = FlagsDef}))
  OFloat32Bin o a b -> def (\r -> emitI (rrr (A.FloatBinary O.WordBits O.Float32 o) r (vreg a) (vreg b)))
  OFloatCmpTree o x' y -> def (\r -> do
    forM_ (ftreeScheduleAt 0 x' ++ ftreeScheduleAt 1 y) $ \case
      FSLeaf v n -> emitI (plain (O.A64 (A.TreeLeaf O.WordBits O.Float64)) [] [any' (vreg v), OI (fromIntegral n)])
      FSNode f n -> emitI (plain (O.A64 (A.TreeNode O.Float64 f)) [] [OI (fromIntegral n)])
    emitI ((plain (O.A64 (A.TreeCompare O.Float64 o)) [any' r] []) {siFlags = FlagsDef}))
  OFloat32CmpTree o x' y -> def (\r -> do
    forM_ (ftreeScheduleAt 0 x' ++ ftreeScheduleAt 1 y) $ \case
      FSLeaf v n -> emitI (plain (O.A64 (A.TreeLeaf O.WordBits O.Float32)) [] [any' (vreg v), OI (fromIntegral n)])
      FSNode f n -> emitI (plain (O.A64 (A.TreeNode O.Float32 f)) [] [OI (fromIntegral n)])
    emitI ((plain (O.A64 (A.TreeCompare O.Float32 o)) [any' r] []) {siFlags = FlagsDef}))
  OFloatTree t -> def (\r -> do
    let (steps, root) = ftreeSchedule t
    forM_ steps $ \case
      FSLeaf v n -> emitI (plain (O.A64 (A.TreeLeaf O.WordBits O.Float64)) [] [any' (vreg v), OI (fromIntegral n)])
      FSNode o n -> emitI (plain (O.A64 (A.TreeNode O.Float64 o)) [] [OI (fromIntegral n)])
    emitI (plain (O.A64 (A.TreeOutput O.WordBits O.Float64)) [any' r] [OI (fromIntegral root)]))
  OFloat32Tree t -> def (\r -> do
    let (steps, root) = ftreeSchedule t
    forM_ steps $ \case
      FSLeaf v n -> emitI (plain (O.A64 (A.TreeLeaf O.WordBits O.Float32)) [] [any' (vreg v), OI (fromIntegral n)])
      FSNode o n -> emitI (plain (O.A64 (A.TreeNode O.Float32 o)) [] [OI (fromIntegral n)])
    emitI (plain (O.A64 (A.TreeOutput O.WordBits O.Float32)) [any' r] [OI (fromIntegral root)]))
  OFloat32Cmp o a b -> def (\r -> emitI ((rrr (A.FloatCompare O.WordBits O.Float32 o) r (vreg a) (vreg b)) {siFlags = FlagsDef}))
  OShift o a b -> def (\r -> shift o r (vreg a) (vreg b))
  OCmp o a b -> def $ \r -> do
    emitI (cmp (vreg a) (vreg b))
    emitI (cset (cmpCond o) r)
  OCmpVal o a b | Just ua <- rawOf a, Just ub <- rawOf b -> def $ \r -> do
    xa <- rawV ua
    xb <- rawV ub
    emitI (cmp xa xb)
    emitI (cset (cmpCond o) r)
  OCmpVal o a b | isJust (rawOf a) || isJust (rawOf b) -> def $ \r -> do
    slow <- freshL "cmpslow"
    done <- freshL "cmpdone"
    bit <- freshV False
    let other = if isJust (rawOf a) then b else a
    emitI (rri A.AndImmediate bit (vreg other) 1)
    emitI (cbz bit slow)
    xo <- freshV False
    emitI (rri A.ShiftRightArithmeticImmediate xo (vreg other) 1)
    let side v = maybe (pure xo) rawV (rawOf v)
    sa <- side a
    sb <- side b
    emitI (cmp sa sb)
    emitI (cset (cmpCond o) r)
    emitI (jump done)
    emitL slow
    ta <- taggedV a
    tb <- taggedV b
    res <- freshV True
    call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (cmpSym o))) Calling.RuntimeCall [ta, tb] (Just res)
    emitI (rri A.ShiftRightArithmeticImmediate r res 8)
    emitL done
  OCmpVal o a b -> def $ \r -> do
    slow <- freshL "cmpslow"
    done <- freshL "cmpdone"
    bit <- freshV False
    both <- freshV False
    emitI (rrr A.And both (vreg a) (vreg b))
    emitI (rri A.AndImmediate bit both 1)
    emitI (cbz bit slow)
    emitI (cmp (vreg a) (vreg b))
    emitI (cset (cmpCond o) r)
    emitI (jump done)
    emitL slow
    res <- freshV True
    call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (cmpSym o))) Calling.RuntimeCall [vreg a, vreg b] (Just res)
    emitI (rri A.ShiftRightArithmeticImmediate r res 8)
    emitL done
  OEqVal eq a b | Just ua <- rawOf a, Just ub <- rawOf b -> def $ \r -> do
    xa <- rawV ua
    xb <- rawV ub
    emitI (cmp xa xb)
    emitI (cset (if eq then O.Equal else O.NotEqual) r)
  OEqVal eq a b | isJust (rawOf a) || isJust (rawOf b) -> def $ \r -> do
    ta <- taggedV a
    tb <- taggedV b
    emitI (cmp ta tb)
    emitI (cset (if eq then O.Equal else O.NotEqual) r)
  OEqVal eq a b -> def $ \r -> do
    slow <- freshL "eqslow"
    done <- freshL "eqdone"
    both <- freshV False
    bit <- freshV False
    emitI (rrr A.And both (vreg a) (vreg b))
    emitI (rri A.AndImmediate bit both 1)
    emitI (cbz bit slow)
    emitI (cmp (vreg a) (vreg b))
    emitI (cset (if eq then O.Equal else O.NotEqual) r)
    emitI (jump done)
    emitL slow
    res <- freshV True
    call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (if eq then "==" else "!="))) Calling.RuntimeCall [vreg a, vreg b] (Just res)
    emitI (rri A.ShiftRightArithmeticImmediate r res 8)
    emitL done
  OCallProduct _ _ -> refuse "internal: a product call outside its result packet"
  OResult _ -> refuse "internal: a product word without its call"
  OCall c as -> do
    when (length as > arityCeiling) (refuse ("a call with more than " ++ show arityCeiling ++ " arguments"))
    def (\r -> call (calleeCodeSymbol c) (Calling.calleeCall (cfgPolicy cfg) c) (map vreg as) (Just r))
  where
    makeCell tid variant fields = def $ \rd -> do
      let literal n = do r <- freshV False; emitI (li r (fromIntegral n)); pure r
          storeHeader offset h = emitI (plain (O.A64 A.StoreHeader) [] [any' rd, any' h, OI offset])
          raw = 8 + 8 * fromIntegral (length fields)
      case bumpCellFor (cfgPolicy cfg) raw of
        Just _ | bumpAllocates (cfgPolicy cfg) && cfgHart cfg == HartX28 -> do
          l <- freshL "bump"
          emitI (Protocol.selectProtocol Calling.AArch64 ((plain (O.Common O.BumpAlloc) [any' rd] [OI raw]) {siAnnotation = EntryLabels l}))
        _ -> do
          size <- freshV False
          emitI (li size raw)
          call (CodeSymbol "fpr_alloc") Calling.RuntimeCall [size] (Just rd)
      storeHeader 0 =<< literal tid
      header <- case variant of
        Left v -> literal v
        Right v -> do
          shifted <- freshV False
          emitI (rri A.ShiftLeftImmediate shifted (vreg v) 3)
          if length fields==2 then pure shifted else do
            extra <- literal (length fields-2)
            encoded <- freshV False
            emitI (rrr A.Add encoded shifted extra)
            pure encoded
      storeHeader 4 header
      forM_ (zip [0..] fields) $ \(index, value) ->
        emitI (plain (O.A64 A.StoreField) [] [any' rd, any' (vreg value), OI (8 + 8 * index)])
    def k = case d of
      Just (v, _) -> k (vreg v)
      Nothing -> refuse ("internal: " ++ take 20 (show op) ++ " without a definition")
    simdPair int e caps base = do
      trap <- freshL "lanes"
      done <- freshL "lanesok"
      emitI (plain (O.A64 A.PairLoad) [] [any' base, OI 16])
      (res, _) <- simdGo caps e (17 :: Int)
      emitI (plain (O.A64 A.PairStore) [] [any' base, OI (fromIntegral res)])
      when int $ forM_ [0, 8] $ \off -> do
        t <- freshV False
        emitI (plain (O.A64 A.LoadField) [any' t] [any' base, OI off])
        n <- freshV False
        emitI (rri A.SignExtend63 n t 0)
        emitI (cmp n t)
        emitI (bcond O.NotEqual trap)
      emitI (jump done)
      emitL trap
      trapCall "fpr_int_overflow_kernel"
      emitL done
    simdGo caps e next = case e of
      SLane -> pure (16, next)
      SCapture n -> do
        emitI (plain (O.A64 A.PairDuplicate) [] [any' (caps !! n), OI (fromIntegral next)])
        pure (next, next + 1)
      SConst n -> do
        t <- freshV False
        emitI (li t n)
        emitI (plain (O.A64 A.PairDuplicate) [] [any' t, OI (fromIntegral next)])
        pure (next, next + 1)
      SInt o x' y -> case o of
        Add -> simdBinary caps O.PairAdd x' y next
        Sub -> simdBinary caps O.PairSub x' y next
        _ -> refuse "an Int SIMD pair supports only add/subtract"
      SFloat o x' y -> case o of
        FAdd -> simdBinary caps O.PairFloatAdd x' y next
        FSub -> simdBinary caps O.PairFloatSub x' y next
        FMul -> simdBinary caps O.PairFloatMul x' y next
        FDiv -> refuse "an F64 SIMD pair supports only add/subtract/multiply"
        FSqrt -> refuse "an F64 SIMD pair supports only add/subtract/multiply"
    simdBinary caps name x' y next = do
      (rx, n1) <- simdGo caps x' next
      (ry, n2) <- simdGo caps y n1
      emitI (plain (O.A64 (A.PairBinary name)) [] [OI (fromIntegral n2), OI (fromIntegral rx), OI (fromIntegral ry)])
      pure (n2, n2 + 1)
    arithImm o r a n = do
      slow <- freshL "slow"
      done <- freshL "done"
      t <- freshV False
      emitI (rri (if o == Add then A.AddImmediate else A.SubtractImmediate) t a n)
      fit t slow
      emitI (mov r t)
      emitI (jump done)
      emitL slow
      b <- freshV False
      emitI (li b n)
      ta <- freshV False
      ta' <- freshV True
      tb <- freshV False
      tb' <- freshV True
      emitI (rri A.ShiftLeftImmediate ta a 1)
      emitI (rri A.OrImmediate ta' ta 1)
      emitI (rri A.ShiftLeftImmediate tb b 1)
      emitI (rri A.OrImmediate tb' tb 1)
      trapPrim (primSymbol o) [ta', tb']
      emitI (li r 0)
      emitL done
    bitA64 = \case BAnd -> A.And; BOr -> A.Or; BXor -> A.Xor
    bitImmA64 = \case BAnd -> A.AndImmediate; BOr -> A.OrImmediate; BXor -> A.XorImmediate
    rawOf v = M.lookup v (siTag small)
    rawV u = case M.lookup u (siConst small) of
      Just n -> do
        t <- freshV False
        emitI (li t n)
        pure t
      Nothing -> pure (vreg u)
    constOf v = rawOf v >>= \u -> M.lookup u (siConst small)
    taggedV v = case rawOf v of
      Just u | S.member v (siLazy small) -> case M.lookup u (siConst small) of
        Just n -> do
          t <- freshV False
          emitI (li t (2 * n + 1))
          pure t
        Nothing -> do
          sh <- freshV False
          t <- freshV False
          emitI (rri A.ShiftLeftImmediate sh (vreg u) 1)
          emitI (rri A.OrImmediate t sh 1)
          pure t
      _ -> pure (vreg v)
    rawKernel o t xa yb slow = case o of
      Add -> emitI (rrr A.Add t xa yb) >> fit t slow
      Sub -> emitI (rrr A.Subtract t xa yb) >> fit t slow
      Mul -> do
        wide <- freshL "skwide"
        fitL <- freshL "skfit"
        emitI (rrr A.Multiply t xa yb)
        forM_ [xa, yb] $ \opnd -> do
          n <- freshV False
          emitI (rri A.SignExtend31 n opnd 0)
          emitI (cmp n opnd)
          emitI (bcond O.NotEqual wide)
        emitI (jump fitL)
        emitL wide
        emitI (cbz yb fitL)
        q <- freshV False
        emitI (rrr A.Divide q t yb)
        emitI (cmp q xa)
        emitI (bcond O.NotEqual slow)
        emitL fitL
        fit t slow
      Div -> do
        emitI (cbz yb slow)
        floorDiv t xa yb
        fit t slow
    arithSmall o r ma mb a b = do
      slow <- freshL "asslow"
      done <- freshL "asdone"
      let unknown = [v | (v, Nothing) <- [(a, ma), (b, mb)]]
      case unknown of
        [v] -> do
          bit <- freshV False
          emitI (rri A.AndImmediate bit (vreg v) 1)
          emitI (cbz bit slow)
        _ -> pure ()
      let rawSide v m = case m of
            Just u -> rawV u
            Nothing -> do
              x' <- freshV False
              emitI (rri A.ShiftRightArithmeticImmediate x' (vreg v) 1)
              pure x'
      xa <- rawSide a ma
      yb <- rawSide b mb
      t <- freshV False
      rawKernel o t xa yb slow
      sh <- freshV False
      emitI (rri A.ShiftLeftImmediate sh t 1)
      emitI (rri A.OrImmediate r sh 1)
      emitI (jump done)
      emitL slow
      ta <- taggedV a
      tb <- taggedV b
      call (CodeSymbol (primSymbol o)) Calling.RuntimeCall [ta, tb] (Just r)
      emitL done
    addConst r x' d' oa ob o = do
      slow <- freshL "acslow"
      done <- freshL "acdone"
      bit <- freshV False
      t <- freshV False
      emitI (rri A.AndImmediate bit x' 1)
      emitI (cbz bit slow)
      if d' == 0 then emitI (mov t x')
      else if d' > 0 && d' < 4096 then emitI (rri A.AddImmediate t x' d')
      else if d' < 0 && d' > -4096 then emitI (rri A.SubtractImmediate t x' (negate d'))
      else do
        dv <- freshV False
        emitI (li dv d')
        emitI (rrr A.Add t x' dv)
      when (d' /= 0) $ do
        emitI (cmp t x')
        emitI (bcond (if d' > 0 then O.Less else O.Greater) slow)
      emitI (mov r t)
      emitI (jump done)
      emitL slow
      ta <- taggedV oa
      tb <- taggedV ob
      call (CodeSymbol (primSymbol o)) Calling.RuntimeCall [ta, tb] (Just r)
      emitL done
    mulConst r x' k oa ob = do
      slow <- freshL "mcslow"
      done <- freshL "mcdone"
      fitL <- freshL "mcfit"
      bit <- freshV False
      xa <- freshV False
      kv <- freshV False
      t <- freshV False
      emitI (rri A.AndImmediate bit x' 1)
      emitI (cbz bit slow)
      emitI (rri A.ShiftRightArithmeticImmediate xa x' 1)
      emitI (li kv k)
      emitI (rrr A.Multiply t xa kv)
      n <- freshV False
      emitI (rri A.SignExtend31 n xa 0)
      emitI (cmp n xa)
      emitI (bcond O.Equal fitL)
      when (k /= 0) $ do
        q <- freshV False
        emitI (rrr A.Divide q t kv)
        emitI (cmp q xa)
        emitI (bcond O.NotEqual slow)
      emitL fitL
      fit t slow
      sh <- freshV False
      emitI (rri A.ShiftLeftImmediate sh t 1)
      emitI (rri A.OrImmediate r sh 1)
      emitI (jump done)
      emitL slow
      ta <- taggedV oa
      tb <- taggedV ob
      call (CodeSymbol (primSymbol Mul)) Calling.RuntimeCall [ta, tb] (Just r)
      emitL done
    arithVal o r a b = do
      slow <- freshL "avslow"
      done <- freshL "avdone"
      both <- freshV False
      bit <- freshV False
      emitI (rrr A.And both a b)
      emitI (rri A.AndImmediate bit both 1)
      emitI (cbz bit slow)
      xa <- freshV False
      yb <- freshV False
      t <- freshV False
      emitI (rri A.ShiftRightArithmeticImmediate xa a 1)
      emitI (rri A.ShiftRightArithmeticImmediate yb b 1)
      rawKernel o t xa yb slow
      sh <- freshV False
      emitI (rri A.ShiftLeftImmediate sh t 1)
      emitI (rri A.OrImmediate r sh 1)
      emitI (jump done)
      emitL slow
      call (CodeSymbol (primSymbol o)) Calling.RuntimeCall [a, b] (Just r)
      emitL done
    arith kernel o r a b = do
      slow <- freshL "slow"
      done <- freshL "done"
      t <- freshV False
      rawKernel o t a b slow
      emitI (mov r t)
      emitI (jump done)
      emitL slow
      if kernel then do
        zero <- freshL "kernelzero"
        when (o == Div) (emitI (cbz b zero))
        trapCall "fpr_int_overflow_kernel"
        when (o == Div) $ do
          emitL zero
          trapCall "fpr_div_zero_kernel"
        emitI (li r 0)
      else do
        ta <- freshV False
        ta' <- freshV True
        tb <- freshV False
        tb' <- freshV True
        emitI (rri A.ShiftLeftImmediate ta a 1)
        emitI (rri A.OrImmediate ta' ta 1)
        emitI (rri A.ShiftLeftImmediate tb b 1)
        emitI (rri A.OrImmediate tb' tb 1)
        trapPrim (primSymbol o) [ta', tb']
        emitI (li r 0)
      emitL done
    floorDiv t a b = do
      ok <- freshL "fdivok"
      q <- freshV False
      p <- freshV False
      remV <- freshV False
      xr <- freshV False
      emitI (rrr A.Divide q a b)
      emitI (mov t q)
      emitI (rrr A.Multiply p q b)
      emitI (rrr A.Subtract remV a p)
      emitI (cbz remV ok)
      emitI (rrr A.Xor xr remV b)
      emitI (cmpi xr 0)
      emitI (bcond O.GreaterEqual ok)
      emitI (rri A.SubtractImmediate t q 1)
      emitL ok
    fit t slow = do
      n <- freshV False
      emitI (rri A.SignExtend63 n t 0)
      emitI (cmp n t)
      emitI (bcond O.NotEqual slow)
    shift o r a b = do
      slow <- freshL "shslow"
      done <- freshL "shdone"
      t <- freshV False
      emitI (cmpi b 64)
      emitI (bcond O.UnsignedAboveEqual slow)
      emitI (rrr (case o of Shl -> A.ShiftLeft; Shr -> A.ShiftRight) t a b)
      emitI (rri A.SignExtend63 r t 0)
      emitI (jump done)
      emitL slow
      ta <- freshV False
      ta' <- freshV True
      tb <- freshV False
      tb' <- freshV True
      emitI (rri A.ShiftLeftImmediate ta a 1)
      emitI (rri A.OrImmediate ta' ta 1)
      emitI (rri A.ShiftLeftImmediate tb b 1)
      emitI (rri A.OrImmediate tb' tb 1)
      res <- freshV True
      call (CodeSymbol ("fpr_g_" ++ mangleName (shiftName o) ++ "_call2")) Calling.RuntimeCall [ta', tb'] (Just res)
      emitI (rri A.ShiftRightArithmeticImmediate r res 1)
      emitL done

selectTerm :: A64Config -> Fn -> SelectFacts -> Maybe BId -> Block -> Se ()
selectTerm cfg fn facts next b = case bTerm b of
  TRet v -> emitI (ret (vreg v))
  TRetProduct vs -> retProduct (map vreg vs)
  TBr target as
    | target == fnEntry fn -> do
        tailJump (CodeSymbol (functionSymbol (fnName fn))) (FprCall TicksFuel) (map vreg as)
    | otherwise -> do
        parallelMovesWith mov (zip (paramsOf target) (map vreg as))
        unless (Just target == next) (emitI (jump (blockLabel target)))
  TCondBr p t as e bs -> condBranchWith mov jump (sfBlockParams facts) next (cbnz (vreg p)) (cbz (vreg p)) t as e bs
  TTailCall c as -> do
    when (length as > arityCeiling) (refuse ("a tail call with more than " ++ show arityCeiling ++ " arguments"))
    tailJump (calleeCodeSymbol c) (Calling.calleeCall (cfgPolicy cfg) c) (map vreg as)
  TUnreachable msg -> do
    modify (\s -> s {selStrings = S.insert msg (selStrings s)})
    emitI (Protocol.selectProtocol Calling.AArch64 (plain (O.A64 A.Panic) [] [OAddr (StaticObject (stringLabel msg))]))
  where
    paramsOf bid = M.findWithDefault [] bid (sfBlockParams facts)

-- ---- placement, layout, rendering --------------------------------------

allocConfig :: Maybe CodeSymbol -> S.Set VReg -> AllocConfig
allocConfig self managed =
  AllocConfig
    { acCalleeSaved = calleeBudget ++ map (Phys . ("d" ++) . show) [8..15 :: Int],
      acCallerSaved = callerPool ++ map (Phys . ("d" ++) . show) [2..7 :: Int],
      acScratch = allocScratch ++ [Phys "d0", Phys "d1"],
      acPreserved = [x 29, Phys "sp", x 28],
      acArrival = \params -> let placed=Calling.arrivalArguments Calling.AArch64 params
        in plain (O.Common O.Params) [fix v p | (Calling.ArgumentRegister p,v)<-placed] []
          : [loadSpill v j | (Calling.HartArgument j,v)<-placed],
      acLoad = \p ref -> plain (O.A64 A.FrameLoad) [OP p] [OF ref 0],
      acStore = \p ref -> plain (O.A64 A.FrameStore) [] [OP p, OF ref 0],
      acMove = \d s' -> plain (O.A64 (if rfClassOf a64RegisterFile d == Just FPR || rfClassOf a64RegisterFile s' == Just FPR then A.FloatMove else A.Move)) [OP d] [OP s'],
      acSlot = \n v -> frameObj n 8 8 (SpillSlot n) (S.member v managed),
      acEarlyDef = \i -> siOpcode i == O.Common O.StoreSpill,
      acClassOf = rfClassOf a64RegisterFile,
      acSelfLoop = self,
      acSpillMoves = False,
      acColdCall = const False
    }

floatPool :: SFn -> SFn
floatPool fn
  | not (any floatItem (sfBody fn)) = fn
  | otherwise = fn {sfBody = evalState (concat <$> mapM item (sfBody fn)) start}
  where
    floatItem (I i) = case siOpcode i of
      O.A64 (A.FloatBinary {}) -> True; O.A64 (A.FloatCompare {}) -> True
      O.A64 (A.TreeOutput {}) -> True; O.A64 (A.TreeLeaf {}) -> True
      _ -> False
    floatItem _ = False
    produced = S.fromList [v | I i <- sfBody fn, floatingDef (siOpcode i), OV v _ <- siDefs i]
    floatingDef (O.A64 (A.FloatBinary O.WordBits _ _)) = True
    floatingDef (O.A64 (A.TreeOutput O.WordBits _)) = True
    floatingDef _ = False
    plainMove i = case (siOpcode i, siDefs i, siUses i) of
      (O.A64 A.Move, [OV d (Any GPR)], [OV src (Any GPR)]) -> Just (d, src)
      _ -> Nothing
    pinned = S.fromList (sfParams fn) `S.union` S.fromList
      [v | I i <- sfBody fn, OV v c <- siDefs i ++ siUses i, c /= Any GPR]
    sources = M.fromListWith (++) ([(d, [Just src]) | I i <- sfBody fn, Just (d, src) <- [plainMove i]]
      ++ [(v, [Nothing]) | I i <- sfBody fn, Nothing <- [plainMove i], OV v _ <- siDefs i])
    floatRead = S.fromList [v | I i <- sfBody fn, floatContext (siOpcode i), OV v _ <- siUses i]
    floatContext (O.A64 (A.FloatBinary O.WordBits _ _)) = True
    floatContext (O.A64 (A.FloatCompare O.WordBits _ _)) = True
    floatContext (O.A64 (A.TreeLeaf O.WordBits _)) = True
    floatContext _ = False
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
    floats = carried produced
    start = 1 + maximum (0 : [n | I i <- sfBody fn, OV (VReg n) _ <- siDefs i ++ siUses i])
    fresh :: RegClass -> State Int Operand
    fresh cls = do n <- get; put (n+1); pure (OV (VReg n) (Any cls))
    fp v = OV v (Any FPR)
    asFloat o@(OV v _) | S.member v floats = pure ([], fp v)
                      | otherwise = do t <- fresh FPR; pure ([I (plain (O.A64 A.FloatMove) [t] [o])], t)
    asFloat _ = error "A64 float pool: non-register float operand"
    asWord o@(OV v constraint) | S.member v floats = do
      t <- fresh GPR
      let use = case t of OV w _ -> OV w constraint; _ -> error "A64 pool: invalid fresh operand"
      pure ([I (plain (O.A64 A.FloatMove) [t] [fp v])], use)
                     | otherwise = pure ([],o)
    asWord o = pure ([],o)
    item (ILabel l) = pure [ILabel l]
    item (I i) = case siOpcode i of
      O.A64 (A.FloatBinary O.WordBits w op)->pooled i (A.FloatBinary O.FloatRegisters w op)
      O.A64 (A.FloatCompare O.WordBits w op)->pooled i (A.FloatCompare O.FloatRegisters w op)
      O.A64 (A.TreeOutput O.WordBits w)->pure [I i {siOpcode=O.A64 (A.TreeOutput O.FloatRegisters w),siDefs=map def (siDefs i)}]
      O.A64 (A.TreeLeaf O.WordBits w) | OV v _ : rest <- siUses i, S.member v floats ->
        pure [I i {siOpcode=O.A64 (A.TreeLeaf O.FloatRegisters w),siUses=fp v:rest}]
      O.A64 A.Move | Just (d, src) <- plainMove i, S.member d floats ->
        pure [I i {siOpcode=O.A64 A.FloatMove,siDefs=[fp d],siUses=[if S.member src floats then fp src else OV src (Any GPR)]}]
      _ -> do
        args <- mapM asWord (siUses i)
        pure (concatMap fst args ++ [I i {siUses=map snd args}])
    pooled i op=do
      args<-mapM asFloat (siUses i)
      pure (concatMap fst args++[I i {siOpcode=O.A64 op,siDefs=map def (siDefs i),siUses=map snd args}])
    def (OV v _) | S.member v floats = fp v
    def o = o

emitFnA64 :: A64Config -> Fn -> Either String NativeFn
emitFnA64 cfg = emitFnA64WithSymbols (publicSymbols (cfgExports cfg)) cfg

emitFnA64WithSymbols :: SymbolPolicy -> A64Config -> Fn -> Either String NativeFn
emitFnA64WithSymbols symbols cfg fn = do
  (sel0, managed, nulls, strs, bigs) <- select cfg fn
  let pooled = if polProfile (cfgPolicy cfg) == QosApp || not (tuneFpPool (cfgTune cfg)) then sel0 else floatPool sel0
      fpValues = S.fromList [v | I i <- sfBody pooled, OV v (Any FPR) <- siDefs i ++ siUses i]
      poolManaged = S.difference managed fpValues
      (sel, entrySlots) = forwardEntry (cfgForwardParams cfg && cfgHart cfg /= HartTlvMachO) (tuneEntryArgs (cfgTune cfg)) (map x [0..7]) fn pooled
  checkForms a64RegisterFile (fnName fn) (sfBody sel0)
  checkForms a64RegisterFile (fnName fn) (sfBody sel)
  either (\e -> Left ("compiler error: " ++ e)) Right (checkFn a64RegisterFile sel)
  let ac = allocConfig (if cfgSelfLoops cfg then Just (CodeSymbol (functionSymbol (fnName fn))) else Nothing) poolManaged
  alloc <- either (\e -> Left ("compiler error: " ++ e)) Right (allocateFn ac sel)
  either (\e -> Left ("compiler error: " ++ e)) Right (checkAllocation ac (fnName fn) (alBody alloc))
  let saves = savedObjs (alSaved alloc)
      objs = saves ++ alSlots alloc ++ entrySlots
      ordinary = layout 16 16 objs
      large = polStackCheck (cfgPolicy cfg) /= StackStatic && lyBytes ordinary > frameCeiling
      ly = if large then layout 24 16 objs else ordinary
      (shallow, allocatedBody) = shallowEntry (polStackCheck (cfgPolicy cfg)) (lyBytes ly) (alBody alloc)
  when (not large && lyBytes ly > frameCeiling) $
    Left ("a frame of " ++ show (lyBytes ly) ++ " bytes exceeds the " ++ show frameCeiling ++ "-byte ceiling (half the runtime's stack headroom)")
  let name = fnName fn
      sym = functionSymbol name
      pairs = savePairs ly saves
      saveItems = [I ((plain (O.A64 A.Save) [] []) {siAnnotation = SaveGroup k}) | (k, _) <- zip [0 :: Int ..] pairs]
      isEntryPseudo it = case it of
        I s -> siOpcode s `elem` map (O.Common . Protocol.entryOpcode) [Protocol.StackAndFuel, Protocol.StackOnly]
        _ -> False
      floatable it = case it of
        ILabel _ -> True
        I s -> isEntryPseudo it || siOpcode s == O.Common O.Params || siOpcode s == O.A64 A.Move
      (headRun, restBody) = span floatable allocatedBody
      entryPseudos = filter isEntryPseudo headRun
      frameless = cfgFramelessEntry cfg && not large && null entrySlots
        && length (sfParams sel) <= 8 && polStackCheck (cfgPolicy cfg) /= StackStatic
        && not (null entryPseudos) && not (any isEntryPseudo restBody)
      afterEntry = filter (not . isEntryPseudo) headRun ++ restBody
      wrapped = if tuneShrinkWrap (cfgTune cfg)
        then shrinkWrap frameless (alSaved alloc) (if frameless then afterEntry else allocatedBody)
        else Nothing
      enterPseudo = I ((plain (O.A64 A.Enter) [] []) {siImplicitDefs = [Phys "sp", x 29, x 16]})
      body = case wrapped of
        Nothing | frameless -> entryPseudos ++ (enterPseudo : saveItems ++ afterEntry)
                | otherwise -> enterPseudo : saveItems ++ allocatedBody
        Just items -> (if frameless then entryPseudos ++ [enterPseudo] else [enterPseudo])
          ++ concatMap (\it -> case it of I s | siOpcode s == O.Common O.SavesHere -> saveItems; _ -> [it]) items
      restores = concatMap (uncurry (pairAccess "ldp" "ldr")) pairs
      reserve = if large then reserveFrame cfg name (toInteger (lyBytes ly)) (length (sfParams sel)) else []
      refills = planBumpRefills 4 body
      refillCode = concat
        [[local cfg name label ++ ":", "    mov "++d++", x30", "    mov x16, #"++show raw,
          "    bl "++Call.runtimeName Call.AllocSaveEntry, "    mov x30, "++d,
          "    mov "++d++", x17", "    ret"] | ((d,raw),label)<-M.toList refills]
      renderOne = renderItem cfg ly large name frameless pairs restores refills
      reserveToks = [TIns (length (filter isAsmInstruction reserve)) FNext False
                (1 + if cfgHart cfg == HartTlvMachO then 3 else 0) | large]
      rendered = weighTicks (polTickWeight (cfgPolicy cfg)) reserveToks renderOne (boundsTokOf 6 refills) body
      toks = reserveToks ++ concatMap (uncurry (boundsTokOf 6 refills)) rendered
      report = analyse toks
      header =
        ["# fn " ++ name ++ " (arity " ++ show (length (sfParams sel)) ++ ") typed-ir a64 frame=" ++ show (lyBytes ly)
           ++ (if large then " reserve=yes" else "")
           ++ (if cfgFramelessEntry cfg then " fless=" ++ show (length entryPseudos) ++ "/" ++ show (length headRun) ++ (if null entrySlots then "" else " fwd") ++ (if frameless then " on" else " off") else "")
           ++ (if shallow then " shallow=yes" else " shallow=no") ++ (if null entrySlots then "" else " forward=yes") ++ (if wrapped == Nothing then "" else " wrapped=yes") ++ " saved=" ++ (case alSaved alloc of [] -> "none"; ps -> intercalate "," (map phys ps)) ++ " " ++ statsLine (alStats alloc)]
          ++ visibilityLines (cfgFormat cfg) WeakDirective (visibilityFor (cfgWeak cfg) symbols name) (gsym cfg sym)
          ++ [gsym cfg sym ++ ":"]
      lines' = header ++ map (\s -> if last s == ':' then s else "    " ++ s) reserve ++ coldSlowPaths (concatMap snd rendered) ++ refillCode ++ [reportLine name report, ""]
  checkForms a64RegisterFile name body
  checkSaveGroups name (length pairs) body
  let stack = Stack.selectedFrame Stack.LinkRegister ly (CodeSymbol (functionSymbol name))
        (["interposable-entry:"++functionSymbol name | visibilityFor (cfgWeak cfg) symbols name == WeakSymbol]
          ++ ["segmented-stack-reservation" | large] ++ ["darwin-tlv-boundary" | cfgHart cfg == HartTlvMachO]) body
  pure (NativeFn name lines' report stack (S.toList nulls) (S.toList strs) [] (S.toList bigs) (usesTick allocatedBody) (usesBump allocatedBody))
