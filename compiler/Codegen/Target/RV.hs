{-# LANGUAGE LambdaCase #-}
-- Direct RV32/RV64 selection from typed IR with an explicit word policy. No RISC-V text from Codegen.hs is
-- consumed here. Checked arithmetic is inline with the Int-domain fit proof;
-- the exact C primitives remain as the slow path, and
-- the shared allocator handles calls, spills, parallel arguments and loops.
module Codegen.Target.RV
  ( RVConfig (..), RVHart (..), rvSelectionRev, rvvPreamble, emitFnRV, emitFnRVWithSymbols, emitFnRVWithSummary, fuelSaveWrapper, allocSaveWrapper ) where

import Codegen.Placement (planBlockEntry)
import qualified Codegen.Summary as SSA
import qualified Codegen.Target.Select as Select
import qualified Codegen.Calling as Calling
import Codegen.Calling (CallConvention(FprCall), FuelEntry(..), TransferResult(..))
import qualified Codegen.Call as Call
import qualified Codegen.Protocol as Protocol
import Codegen.Allocate
import Codegen.Bounds
import Codegen.Frame
import qualified Codegen.Stack as Stack
import Codegen.IR
import Codegen.Policy
import Codegen.Selected hiding (plain)
import Codegen.Annotation (EntryPoint(..),entryLabel)
import qualified Codegen.Opcode as O
import qualified Codegen.Opcode.RV as R
import Codegen.Target.RV.Forms (checkForms)
import qualified Codegen.Target.RV.ScalarAdapters as Scalar
import Codegen.Target.Common
import Control.Monad (forM_, unless, when)
import Control.Monad.State.Strict
import Data.List (isPrefixOf, intercalate)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import qualified Data.Set as S

rvSelectionRev :: Int
rvSelectionRev = 39 -- range-independent branches in large functions

-- Native startup, shared by every RVV unit. The runtime calls the surviving
-- COMDAT definition on each hart; ordinary builds retain its weak no-op.
-- VS=Dirty (both bits) permits vector instructions from machine mode.
rvvPreamble :: Bool -> [String]
rvvPreamble False = []
rvvPreamble True =
  [ "    .option arch, +v",
    "    .section .text.fpr_rvv_enable,\"axG\",@progbits,fpr_rvv_enable,comdat",
    "    .balign 4",
    "    .globl fpr_rvv_enable",
    "fpr_rvv_enable:",
    "    li t0, 0x600",
    "    csrs mstatus, t0",
    "    ret",
    "    .text", "" ]

-- HartTp: the hart pointer is tp (bare metal, QOS); HartTls: the posix
-- runtime's thread-local cell, local-exec (an executable); HartTlsIe: the
-- same cell through initial-exec TLS, the GOT entry a loaded posix module
-- resolves against its host's cell (RV64.lowerPosixRV64's shared form)
-- HartQos: a loaded QOS app or plugin borrows the host's thread-local cell
-- through the displacement QOS publishes in fpr_g_tlsoff (RV64.lowerQosRV64)
data RVHart = HartTp | HartTls | HartTlsIe | HartQos deriving (Eq, Show)
data RVConfig = RVConfig
  { cfgWidth :: Width, cfgPolicy :: Policy, cfgHart :: RVHart, cfgExports :: S.Set String,
    cfgWeak :: Bool, cfgSelfLoops :: Bool }

p :: String -> Phys
p = Phys
args, callers, saved, scratch :: [Phys]
args = Calling.argumentRegisters Calling.RiscV
callers = Calling.callerClobbers Calling.RiscV
-- s11 is the fuel counter (runtime/fpr.h fpr_fuel_set), never a value's
saved = map (p . ("s" ++) . show) [1..10 :: Int]
scratch = map p ["t0", "t1", "t2"]
reserved :: [Phys]
reserved = map p ["zero", "ra", "sp", "gp", "tp", "s0", "s11", "t3", "t4", "t5", "t6"]
regFile :: RegisterFile
regFile = RegisterFile (\r -> if S.member r regFileMembers then Just GPR else Nothing) reserved

-- built once: the allocator asks for every operand
regFileMembers :: S.Set Phys
regFileMembers = S.fromList (callers ++ saved ++ reserved)
vreg :: VId -> VReg
vreg (VId n) = VReg n
anyV :: VReg -> Operand
anyV v = OV v (Any GPR)
fixed :: VReg -> Phys -> Operand
fixed v r = OV v (Fix r)
label :: BId -> Label
label (BId n) = Label ("b" ++ show n)

-- A function-local builder. Every temporary is an ordinary selected value.
data Sel = Sel { nextV :: Int, nextL :: Int, items :: [Item], nulls :: S.Set (Int, Int), strings :: S.Set String, boxedFloats :: S.Set (Width,Integer), bigInts :: S.Set Integer,
                 rare :: [(Label, RareCause, String)], -- the exact-Int slow paths
                 called, smallCalls :: [String] } -- every direct call's symbol, and those on proved-small Ints
type S = StateT Sel (Either String)
emit :: SInstr -> S ()
emit i = modify (\s -> s {items = I i : items s})
mark :: Label -> S ()
mark l = modify (\s -> s {items = ILabel l : items s})
-- an exact-Int slow path: its label, when it runs, the runtime entry it calls
markRare :: RareCause -> String -> Label -> S ()
markRare cause entryName l = modify (\s -> s {rare = (l, cause, entryName) : rare s}) >> mark l
fresh :: S VReg
fresh = do n <- gets nextV; modify (\s -> s {nextV = n+1}); pure (VReg n)
freshLabel :: S Label
freshLabel = do n <- gets nextL; modify (\s -> s {nextL = n+1}); pure (Label ("edge" ++ show n))
plain :: O.Opcode -> [Operand] -> [Operand] -> SInstr
plain = plainOpcode

li :: VReg -> Integer -> S ()
li d n = emit (plain (O.RV R.Literal) [anyV d] [OI n])
rr :: R.Opcode -> VReg -> VReg -> VReg -> S ()
rr op d a b = emit (plain (O.RV op) [anyV d] [anyV a, anyV b])
ri :: R.Opcode -> VReg -> VReg -> Integer -> S ()
ri op d a n = emit (plain (O.RV op) [anyV d] [anyV a, OI n])
address :: VReg -> AddressSymbol -> S ()
address d sym = emit (plain (O.RV R.Address) [anyV d] [OAddr sym])
branch :: VReg -> Label -> S ()
branch v l = emit ((plain (O.RV R.BranchNonzero) [] [anyV v, OL l]) {siControl = CondTo [l]})
jump :: Label -> S ()
jump l = emit ((plain (O.RV R.Jump) [] [OL l]) {siControl = JumpTo l})
loadAt :: R.Opcode -> VReg -> VReg -> Integer -> S ()
loadAt op d base off = emit ((plain (O.RV op) [anyV d] [anyV base, OI off]) {siImplicitDefs = [p "t6"]})
storeAt :: R.Opcode -> VReg -> VReg -> Integer -> S ()
storeAt op base value off = emit ((plain (O.RV op) [] [anyV base, anyV value, OI off]) {siImplicitDefs = [p "t6"]})

stage :: CallConvention -> [VReg] -> S ()
stage convention vs = do
  staged <- lift (Calling.stagedArguments Calling.RiscV convention vs)
  forM_ [(n,v) | (Calling.HartArgument n,v)<-staged] $ \(n,v) ->
    emit ((plain (O.Common O.StoreSpill) [] [anyV v,OI (toInteger n)]) {siImplicitDefs=map p ["t3","t4"]})
call :: CodeSymbol -> CallConvention -> [VReg] -> Maybe VReg -> Bool -> S ()
call sym@(CodeSymbol target) convention vs result tailCall = do
  modify (\s -> s {called = target : called s})
  stage convention vs
  selected <- lift (Calling.selectTransfer Calling.RiscV convention
    (if tailCall then TailTransfer else maybe DiscardResult (const WordResult) result) sym vs result
    ((plain (if tailCall then O.Common O.TailJump else O.RV R.Call) [] [])
      {siImplicitDefs=if tailCall then map p ["sp","s0","ra","t3"] else []}))
  emit selected
-- A private product call answers in the declared result register bank.
callProduct :: CodeSymbol -> CallConvention -> [VReg] -> [VReg] -> S ()
callProduct sym convention vs results = do
  stage convention vs
  selected <- lift (Calling.selectProductTransfer Calling.RiscV convention sym vs results (plain (O.RV R.Call) [] []))
  emit selected
-- a call into a noreturn runtime trap: it ends the path (Calling.NeverReturns)
trapCall :: String -> S ()
trapCall s = do
  selected <- lift (Calling.selectTransfer Calling.RiscV Calling.RuntimeCall NeverReturns (CodeSymbol s) [] Nothing (plain (O.RV R.Call) [] []))
  emit selected
calleeSym :: Callee -> CodeSymbol
calleeSym = calleeCodeSymbol
entry :: Protocol.EntryChecks -> S ()
entry checks = freshLabel >>= emit . Protocol.entryInstruction Calling.RiscV checks
boxed :: VReg -> S VReg
boxed v = do t <- fresh; d <- fresh; ri R.ShiftLeftImmediate t v 1; ri R.OrImmediate d t 1; pure d

-- Checked Int arithmetic agrees with Codegen.Eval and runtime/runtime.c: the
-- fast path computes on the raw words and checks the Int-domain fit (the word
-- overflow of +- and the mulh sign check coincide with the C primitive's
-- __builtin_*_overflow, and the fit shift is its fits_int); the slow path
-- either retags the ORIGINAL operands and re-enters the C primitive, whose
-- panic text and failure order are the language's, or traps with the kernel
-- diagnostics. Operands are always in the Int domain, so re-tagging
-- reconstructs the primitive's exact arguments and both paths trap together.
-- A zero divisor branches to the slow path BEFORE dividing: RISC-V div by
-- zero returns -1 instead of trapping, and -1 would pass the fit check.
arithRare :: ArithOp -> RareCause
arithRare op = if op == Div then IntNotSmallOrZero else IntNotSmall

arith :: Integer -> Bool -> ArithOp -> VReg -> VReg -> VReg -> S ()
cmpSym :: CmpOp -> String
cmpSym = \case Lt -> "<"; Gt -> ">"; Le -> "<="; Ge -> ">="; Eq -> "=="; Ne -> "!="

bitRV :: BitOp -> R.Opcode
bitRV = \case BAnd -> R.And; BOr -> R.Or; BXor -> R.Xor

-- The ordinary and raw ABIs use different slow calls, but share the
-- small-Int contract. Check both tags before interpreting either word.
checkedTaggedArith :: Integer -> ArithOp -> VReg -> VReg -> VReg -> Label -> S ()
checkedTaggedArith w op result a b slow = do
  both <- fresh; bit <- fresh; badTag <- fresh
  rr R.And both a b
  ri R.AndImmediate bit both 1
  ri R.XorImmediate badTag bit 1
  branch badTag slow
  x <- fresh; y <- fresh
  ri R.ShiftRightArithmeticImmediate x a 1
  ri R.ShiftRightArithmeticImmediate y b 1
  exactSmall w op result x y slow slow

arithVal :: Integer -> ArithOp -> VReg -> VReg -> VReg -> S ()
arithVal w op d a b = do
  slow <- freshLabel; done <- freshLabel
  result <- fresh
  checkedTaggedArith w op result a b slow
  sh <- fresh
  ri R.ShiftLeftImmediate sh result 1
  ri R.OrImmediate d sh 1
  jump done
  markRare (arithRare op) ("fpr_prim_fn_" ++ mangleName (arithSymbol op)) slow
  call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (arithSymbol op))) Calling.RuntimeCall [a, b] (Just d) False
  mark done

arith w kernel op d x y = do
  slow <- freshLabel; zero <- freshLabel; done <- freshLabel
  result <- fresh
  exactSmall w op result x y slow (if kernel then zero else slow)
  emit (plain (O.RV R.Move) [anyV d] [anyV result]); jump done
  markRare (arithRare op) ("fpr_prim_fn_" ++ mangleName (arithSymbol op)) slow
  if kernel then trapCall "fpr_int_overflow_kernel" else do
    tx <- boxed x; ty <- boxed y; t <- fresh
    call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (arithSymbol op))) Calling.RuntimeCall [tx,ty] (Just t) False
    ri R.ShiftRightArithmeticImmediate d t 1
  when kernel $ do
    mark zero; trapCall "fpr_div_zero_kernel"
    li d 0 -- both trap entries are noreturn; define d for the allocation oracle
  mark done

-- OArithFits (Codegen.RawInts): 1 when the exact result of two small Ints
-- is a small Int (Div: and the divisor is not 0), else 0
arithFits :: Integer -> ArithOp -> VReg -> VReg -> VReg -> S ()
arithFits w op d x y = do
  no <- freshLabel; done <- freshLabel
  result <- fresh
  exactSmall w op result x y no no
  li d 1; jump done
  mark no
  li d 0
  mark done

-- the exact operation on two untagged small Ints into result, branching to
-- slow when it leaves the small range and to zero on a zero divisor
exactSmall :: Integer -> ArithOp -> VReg -> VReg -> VReg -> Label -> Label -> S ()
exactSmall w op result x y slow zero = do
  let failUnlessEqual lhs rhs = do bad <- fresh; rr (R.Compare Ne) bad lhs rhs; branch bad slow
  case op of
    Add -> rr R.Add result x y
    Sub -> rr R.Subtract result x y
    Mul -> do
      rr R.Multiply result x y
      high <- fresh; sign <- fresh
      rr R.MultiplyHigh high x y
      ri R.ShiftRightArithmeticImmediate sign result (8*w-1)
      failUnlessEqual high sign
    Div -> do
      isZero <- fresh; z <- fresh; li z 0
      rr (R.Compare Eq) isZero y z; branch isZero zero
      ok <- freshLabel
      p <- fresh; remV <- fresh; xr <- fresh; rZero <- fresh; nonNeg <- fresh; one <- fresh
      rr R.Divide result x y
      rr R.Multiply p result y
      rr R.Subtract remV x p
      rr (R.Compare Eq) rZero remV z; branch rZero ok
      rr R.Xor xr remV y
      rr (R.Compare Ge) nonNeg xr z; branch nonNeg ok
      li one 1
      rr R.Subtract result result one
      mark ok
  shifted <- fresh; fit <- fresh
  ri R.ShiftLeftImmediate shifted result 1; ri R.ShiftRightArithmeticImmediate fit shifted 1
  failUnlessEqual fit result
parallel :: [(VReg,VReg)] -> S ()
parallel pairs = do
  -- Simultaneous block arguments: first copy every source to a fresh value.
  staged <- mapM (\(d,s) -> do t <- fresh; emit (plain (O.RV R.Move) [anyV t] [anyV s]); pure (d,t)) pairs
  forM_ staged $ \(d,t) -> emit (plain (O.RV R.Move) [anyV d] [anyV t])

select :: RVConfig -> SSA.Summary -> Either String (SFn, S.Set VReg, Sel)
select cfg summary = do
  validatePolicy (cfgPolicy cfg)
  unless (cfgWidth cfg == policyWidth (cfgPolicy cfg)) (Left "RISC-V word width disagrees with the IR policy")
  unless (all (intFitsWidth (cfgWidth cfg)) [n | b <- fnBlocks fn, Instr _ (OConstInt n) <- bInstrs b]) (Left "RISC-V literal is outside the target Int range")
  let defs = M.toList (SSA.valueTypes summary)
      params = [vreg v | b <- fnBlocks fn, bId b == fnEntry fn, (v, _) <- bParams b]
      managed = S.fromList [vreg v | (v, TVal) <- defs]
      start = SSA.nextValue summary
      ctx = RVSelCtx
        { rvCfg = cfg,
          rvFn = fn,
          rvWordBytes = toInteger (wordBytes cfg),
          rvMinSmall = if cfgWidth cfg == W32 then -(2 ^ (30 :: Int)) else -(2 ^ (62 :: Int)),
          rvLoadWord = if cfgWidth cfg == W32 then R.Load32 else R.Load64,
          rvStoreWord = if cfgWidth cfg == W32 then R.Store32 else R.Store64,
          rvFacts = Select.computeSelectFactsWith summary,
          rvIntSource = intSources fn
        }
  when (length params > arityCeiling) (Left ("arity above " ++ show arityCeiling))
  unless (all ((`elem` [TVal, TInt, TPred, TAddr]) . snd) defs) (Left "RV64: a raw or float-register value is not legalized")
  (_, st) <- runStateT (mapM_ (rvSelectBlock ctx) (fnBlocks fn)) (Sel start 0 [] S.empty S.empty S.empty S.empty [] [] [])
  pure (SFn (fnName fn) params (reverse (items st)), managed, st)
  where
    fn = SSA.summaryFn summary

-- The values that are Ints whenever the returned parameters of the function
-- are: a parameter itself, a tagged word, the result of exact-Int
-- arithmetic, and a block parameter every edge gives such a value.
intSources :: Fn -> VId -> Maybe (S.Set Int)
intSources fn = \v -> M.findWithDefault Nothing v settled
  where
    params = M.fromList [(v, Just (S.singleton i)) | b <- fnBlocks fn, bId b == fnEntry fn, (i, (v, _)) <- zip [0 ..] (bParams b)]
    defined = M.fromList [(v, if isInt op then Just S.empty else Nothing) | b <- fnBlocks fn, Instr (Just (v, _)) op <- bInstrs b]
    fixedSources = M.union params defined
    isInt = \case OTag _ -> True; OArithVal {} -> True; OBitVal {} -> True; OBigInt _ -> True; _ -> False
    incoming = M.fromListWith (++) [(v, [a]) | b <- fnBlocks fn, (to, as) <- termSuccs (bTerm b), to /= fnEntry fn, (v, a) <- zip (paramsOf to) as]
    paramsOf to = [v | b <- fnBlocks fn, bId b == to, (v, _) <- bParams b]
    -- from "every edge does" down: a source is only ever taken away or widened
    settled = settle (M.union fixedSources (Just S.empty <$ incoming))
    settle known
      | known' == known = known
      | otherwise = settle known'
      where known' = M.union fixedSources (M.map (fmap S.unions . mapM (\a -> M.findWithDefault Nothing a known)) incoming)

-- What the cycle analysis of the linked image reads (Common.PathFacts).
-- buildFunction numbers the entry block 0, and a branch to it is a self
-- tail call; formSelfLoop moves the entry in front of that block, and where
-- it did not, the allocator's loopForm labels the loop.
pathFacts :: Fn -> Sel -> [Item] -> PathFacts
pathFacts fn st body = PathFacts
  { pfRare = [(local fn l, cause, entryName) | (l, cause, entryName) <- reverse (rare st)],
    pfSmallCalls = [e | e <- S.toList (S.fromList (smallCalls st)),
                        count e (called st) == count e (smallCalls st) + count e [e' | (_, _, e') <- rare st]],
    pfSelfLoop = [local fn l | l <- loops, ILabel l `elem` body] }
  where
    count e = length . filter (== e)
    source = BId 0
    loops
      | fnEntry fn == source = [Label "m3loop"]
      | or [bTerm b `elem` [TBr source as | TBr _ as <- [bTerm b]] | b <- fnBlocks fn, bId b == fnEntry fn] = [label source]
      | otherwise = []

-- The tick's slow path: a unit-local wrapper saves ra, t0..t6 and a0..a7
-- on the actor's stack around fpr_fuel_exhausted (16 words, 16-byte aligned).
fuelSaveWrapper :: Width -> [String]
fuelSaveWrapper width =
  ["    .text", "    .balign 4", Call.runtimeName Call.FuelSaveEntry ++ ":", "    addi sp, sp, -" ++ show (16 * w)]
  ++ ["    " ++ st ++ " " ++ r ++ ", " ++ show (w * k) ++ "(sp)" | (k, r) <- zip [0 :: Int ..] saved]
  ++ ["    call " ++ Call.runtimeName Call.FuelEntry]
  ++ ["    " ++ ld ++ " " ++ r ++ ", " ++ show (w * k) ++ "(sp)" | (k, r) <- zip [0 :: Int ..] saved]
  ++ ["    addi sp, sp, " ++ show (16 * w), "    ret", ""]
  where
    w = if width == W32 then 4 else 8 :: Int
    st = if width == W32 then "sw" else "sd"
    ld = if width == W32 then "lw" else "ld"
    saved = "ra" : map (("t" ++) . show) [0 .. 6 :: Int] ++ map (("a" ++) . show) [0 .. 7 :: Int]

-- The inline bump's refill: a unit-local wrapper saving ra, t0..t2, t6 and
-- a0..a7 around fpr_alloc (t3..t5 are the bump's declared scratch); the raw
-- size arrives in t3 and the cell returns in t3.
allocSaveWrapper :: Width -> [String]
allocSaveWrapper width =
  ["    .text", "    .balign 4", Call.runtimeName Call.AllocSaveEntry ++ ":", "    addi sp, sp, -112"]
  ++ ["    " ++ save ++ " " ++ r ++ ", " ++ show (bytes * k) ++ "(sp)" | (k, r) <- zip [0 :: Int ..] saved]
  ++ ["    mv a0, t3", "    call " ++ Call.runtimeName Call.AllocEntry, "    mv t3, a0"]
  ++ ["    " ++ load ++ " " ++ r ++ ", " ++ show (bytes * k) ++ "(sp)" | (k, r) <- zip [0 :: Int ..] saved]
  ++ ["    addi sp, sp, 112", "    ret", ""]
  where
    (bytes,save,load) = if width == W32 then (4,"sw","lw") else (8,"sd","ld")
    saved = ["ra", "t0", "t1", "t2", "t6"] ++ map (("a" ++) . show) [0 .. 7 :: Int]

allocConfig :: RVConfig -> Fn -> S.Set VReg -> AllocConfig
allocConfig cfg fn managed = AllocConfig
  { acCalleeSaved = saved, acCallerSaved = args, acScratch = scratch,
    acPreserved = map p ["sp","s0","gp","tp"], acClassOf = rfClassOf regFile,
    acArrival = \vs -> let placed=Calling.arrivalArguments Calling.RiscV vs
      in plain (O.Common O.Params) [fixed v p | (Calling.ArgumentRegister p,v)<-placed] [] :
        [(plain (O.Common O.LoadSpill) [anyV v] [OI (toInteger n)]) {siImplicitDefs=map p ["t3","t4"]} | (Calling.HartArgument n,v)<-placed],
    acLoad = \r ref -> (plain (O.RV R.FrameLoad) [OP r] [OF ref 0]) {siImplicitDefs = [p "t6"]},
    acStore = \r ref -> (plain (O.RV R.FrameStore) [] [OP r,OF ref 0]) {siImplicitDefs = [p "t6"]},
    acMove = \d s -> plain (O.RV R.Move) [OP d] [OP s],
    acSlot = \n v -> frameObj n (wordBytes cfg) (wordBytes cfg) (SpillSlot n) (S.member v managed),
    acEarlyDef = const False,
    acSelfLoop = if cfgSelfLoops cfg then Just (CodeSymbol (functionSymbol (fnName fn))) else Nothing,
    acSpillMoves = False, acColdCall = const False }

emitFnRV :: RVConfig -> Fn -> Either String NativeFn
emitFnRV cfg=emitFnRVWithSymbols (publicSymbols (cfgExports cfg)) cfg

emitFnRVWithSymbols :: SymbolPolicy -> RVConfig -> Fn -> Either String NativeFn
emitFnRVWithSymbols symbols cfg = emitFnRVWithSummary symbols cfg . SSA.summarize

emitFnRVWithSummary :: SymbolPolicy -> RVConfig -> SSA.Summary -> Either String NativeFn
emitFnRVWithSummary symbols cfg summary = do
  let fn = SSA.summaryFn summary
  (sf, managed, st) <- select cfg summary
  let ac = allocConfig cfg fn managed
  checkForms regFile (fnName fn) (sfBody sf)
  Select.AllocatedFrame allocation saveObjects (NativeFrame large ly ordinaryBytes) shallow body <-
    Select.allocateFrame (RVFrame (cfgWidth cfg)) (polStackCheck (cfgPolicy cfg)) regFile ac sf []
  let reg (Phys r) = r
      off ref = toInteger (lyOffset ly M.! ref)
      w = toInteger (wordBytes cfg)
      ld = if cfgWidth cfg == W32 then "lw" else "ld"
      stWord = if cfgWidth cfg == W32 then "sw" else "sd"
      saves = concat [memory stWord r "s0" (off (foRef o)) | o <- saveObjects, SavedRegister r <- [foKind o]]
      restores = concat [memory ld r "s0" (off (foRef o)) | o <- saveObjects, SavedRegister r <- [foKind o]]
      n = toInteger (lyBytes ly)
      prologue = (if large then reserveFrame cfg fn n (length (sfParams sf)) (cfgHart cfg /= HartTp && ordinaryBytes <= frameCeiling) else [])
        ++ adjust "sp" "sp" (-n) ++ memory stWord "ra" "sp" (n-w) ++ memory stWord "s0" "sp" (n-2*w)
        ++ adjust "s0" "sp" n ++ (if large then memory stWord "t3" "s0" (-3*w) else []) ++ saves
      refills = planBumpRefills 4 body
      refillCode = concat
        [[local fn label ++ ":", "    mv "++d++", ra", "    li t3, "++show raw,
          "    call "++Call.runtimeName Call.AllocSaveEntry, "    mv ra, "++d,
          "    mv "++d++", t3", "    ret"] | ((d,raw),label)<-M.toList refills]
      renderWith = render cfg fn ly large restores refills
      -- A line expands to at most eight RV instructions (a full-width li).
      -- Allow another line per line for tick reweighting. If the whole body
      -- fits even at that bound, every block-to-block jal is in range.
      wideBranches = not (null (drop (1048576 `div` 64 - 1)
                              (concatMap (renderWith False) body)))
      renderOne = renderWith wideBranches
      prologueToks = [TIns (instructionCost prologue) FNext False (if large then 1 else 0)]
      (rendered,report) = measureNativeBody (polTickWeight (cfgPolicy cfg)) prologueToks instructionCost 7 refills renderOne body
      name = fnName fn
      frameDescription = show n
                 ++ (if large then " reserve=yes" else "") ++ (if shallow then " shallow=yes" else " shallow=no") ++ " saved="
                 ++ (if null (alSaved allocation) then "none" else intercalate "," (map reg (alSaved allocation))) ++ " " ++ statsLine (alStats allocation)
      header = ["# fn " ++ name ++ " (arity " ++ show (length (sfParams sf)) ++ ") typed-ir rv" ++ show (widthBits (cfgWidth cfg)) ++ " frame=" ++ frameDescription]
          ++ ["    .section .text." ++ functionSymbol name ++ ",\"ax\",@progbits" | polProfile (cfgPolicy cfg) `elem` [BuiltinArc,BuiltinWord32]]
          ++ ["    .balign 4" | polProfile (cfgPolicy cfg) `elem` [BuiltinArc,BuiltinWord32]]
          ++ visibilityLines ELF WeakDirective (visibilityFor (cfgWeak cfg) symbols name) (functionSymbol name)
          ++ [functionSymbol name ++ ":"]
  checkForms regFile name body
  let stack = nativeStackFrame Stack.LinkRegister ly name (visibilityFor (cfgWeak cfg) symbols name)
                large False body
  pure (NativeFn name frameDescription (header ++ map ("    " ++) prologue ++ rendered ++ refillCode ++ [reportLine name report, ""]) report stack (S.toList (nulls st)) (S.toList (strings st)) (S.toList (boxedFloats st)) (S.toList (bigInts st)) (usesTick body) (usesBump body) (pathFacts fn st body))

-- The printer expands only selected RV64 instructions/pseudos. t6 is
-- reserved for offsets outside the signed 12-bit displacement range.
adjust :: String -> String -> Integer -> [String]
adjust d s n | n >= -2048 && n <= 2047 = ["addi " ++ d ++ ", " ++ s ++ ", " ++ show n]
             | otherwise = ["li t6, " ++ show n, "add " ++ d ++ ", " ++ s ++ ", t6"]
memory :: String -> String -> String -> Integer -> [String]
memory op r base n | n >= -2048 && n <= 2047 = [op ++ " " ++ r ++ ", " ++ show n ++ "(" ++ base ++ ")"]
                   | otherwise = adjust "t6" base n ++ [op ++ " " ++ r ++ ", 0(t6)"]
-- A large entry checks its full decrement while SP is still untouched. On
-- a miss, only a bounded staging frame is written on the caller's headroom.
-- All 64 possible parameters, including the hart cells, survive the C call.
reserveFrame :: RVConfig -> Fn -> Integer -> Int -> Bool -> [String]
reserveFrame cfg fn bytes argc foreignWindow =
  ["li t5, " ++ show bytes, "bltu sp, t5, " ++ slow]
  ++ hartRead cfg ++ memory ld "t5" "t3" (57*w)
  -- A zero low bound is the existing runtime's unchecked foreign-stack
  -- window. Preserve the previously admitted TLS/QOS ceiling there; new
  -- sizes require an explicit bounded window or an actor-owned reserve.
  ++ ["beqz t5, " ++ if foreignWindow then fast else slow] ++ adjust "t4" "sp" (-bytes)
  ++ ["sub t4, t4, t5"] ++ memory ld "t5" "t3" (58*w)
  ++ ["bltu t4, t5, " ++ fast, slow ++ ":"]
  ++ adjust "sp" "sp" (-stageBytes)
  ++ concat [memory st reg "sp" (fromIntegral i*w) | (i,reg) <- zip [0..] (take argc (map (("a"++) . show) [0..7::Int]))]
  ++ hartRead cfg
  ++ concat [memory ld "t4" "t3" (fromIntegral (i-7)*w) ++ memory st "t4" "sp" (fromIntegral i*w) | i <- [8..argc-1]]
  ++ memory st "ra" "sp" (fromIntegral argc*w)
  ++ adjust "a0" "sp" stageBytes ++ ["li a1, " ++ show bytes, ("call " ++ Call.runtimeName Call.ReserveStackEntry), "mv t5, a0"]
  ++ hartRead cfg
  ++ concat [memory ld "t4" "sp" (fromIntegral i*w) ++ memory st "t4" "t3" (fromIntegral (i-7)*w) | i <- [8..argc-1]]
  ++ concat [memory ld reg "sp" (fromIntegral i*w) | (i,reg) <- zip [0..] (take argc (map (("a"++) . show) [0..7::Int]))]
  ++ memory ld "ra" "sp" (fromIntegral argc*w)
  ++ adjust "t3" "sp" stageBytes
  ++ ["beqz t5, " ++ same, "mv sp, t5", "j " ++ ready, same ++ ":", "mv sp, t3", "j " ++ ready,
      fast ++ ":", "mv t3, sp", ready ++ ":"]
  where
    w = toInteger (wordBytes cfg)
    ld = if cfgWidth cfg == W32 then "lw" else "ld"
    st = if cfgWidth cfg == W32 then "sw" else "sd"
    stageBytes = ((fromIntegral (argc+1)*w+15) `div` 16)*16
    slow = local fn (Label "reserve_slow")
    fast = local fn (Label "reserve_fast")
    same = local fn (Label "reserve_same")
    ready = local fn (Label "reserve_ready")

hartRead :: RVConfig -> [String]
hartRead cfg = case cfgHart cfg of
  HartTp -> ["mv t3, tp"]
  HartTls -> ["lui t3, %tprel_hi(fpr_posix_hart)", "add t3, t3, tp, %tprel_add(fpr_posix_hart)", ld ++ " t3, %tprel_lo(fpr_posix_hart)(t3)"]
  HartTlsIe -> ["la.tls.ie t3, fpr_posix_hart", "add t3, t3, tp", ld ++ " t3, 0(t3)"]
  HartQos -> ["lla t3, fpr_g_tlsoff", ld ++ " t3, 0(t3)", "add t3, t3, tp", ld ++ " t3, 0(t3)"]
  where ld = if cfgWidth cfg == W32 then "lw" else "ld"

render :: RVConfig -> Fn -> Layout -> Bool -> [String] -> BumpRefills -> Bool -> Item -> [String]
render _ fn _ _ _ _ _ (ILabel l) = [local fn l ++ ":"]
render cfg fn ly large restores pools wideBranches (I i) = map (\s -> if last s == ':' then s else "    " ++ s) (go (siOpcode i) (siDefs i) (siUses i))
  where
    blockJump target = if wideBranches then "jump " ++ local fn target ++ ", t6" else "j " ++ local fn target
    r (OP (Phys name)) = name
    r o = error ("RV64 unplaced operand " ++ show o)
    num (OI n) = n
    num o = error ("RV64 non-immediate " ++ show o)
    off ref = toInteger (lyOffset ly M.! ref)
    w = toInteger (wordBytes cfg)
    ld = if cfgWidth cfg == W32 then "lw" else "ld"
    stWord = if cfgWidth cfg == W32 then "sw" else "sd"
    epilogue = restores ++ ["mv t3, s0"] ++ memory ld "ra" "s0" (-w) ++ memory ld "s0" "s0" (-2*w) ++ (if large then memory ld "sp" "t3" (-3*w) else ["mv sp, t3"])
    hart = hartRead cfg
    l point = local fn (entryLabel i point)
    stack = [ld ++ " t5, " ++ show (57*w) ++ "(t3)", "sub t4, sp, t5", ld ++ " t5, " ++ show (58*w) ++ "(t3)", "bltu t4, t5, " ++ l StackReady, ("call " ++ Call.runtimeName Call.GrowStackEntry), "beqz a0, " ++ l SameStack, "mv sp, a0", l SameStack ++ ":"] ++ hart ++ [l StackReady ++ ":"]
    -- The inline bump (Protocol BumpAllocate; runtime/fpr.h bump_slab): t3
    -- is the hart and then the pool, t4 the window's slab, t5 a scratch word,
    -- d the new cell's end and then the cell.  Every test precedes every
    -- store; the refill passes the raw size in t3 and takes the cell in t3
    -- from fpr_alloc_save_local, which preserves every allocatable register.
    bump d c =
      let t = bcTotal c
          cell k = show (w * (1 + toInteger k))
          wd k = show (w * k)
          refill = l BumpRefill
          done = l BumpDone
          -- RV32 cells may have up to three trailing padding words.
          -- The slab backlink stays eight bytes before the payload on both ABIs.
       in hart
          ++ [ ld ++ " t4, " ++ cell bumpSlabCell ++ "(t3)",
               "beqz t4, " ++ refill,
               ld ++ " t5, " ++ cell bumpBucketsCell ++ "(t3)",
               ld ++ " t5, " ++ show (w * bcIndex c) ++ "(t5)",
               "bnez t5, " ++ refill,
               ld ++ " " ++ d ++ ", " ++ wd bumpSlabHp ++ "(t4)",
               "addi " ++ d ++ ", " ++ d ++ ", " ++ show t,
               ld ++ " t5, " ++ wd bumpSlabEnd ++ "(t4)",
               "bltu t5, " ++ d ++ ", " ++ refill,
               stWord ++ " " ++ d ++ ", " ++ wd bumpSlabHp ++ "(t4)",
               ld ++ " t5, " ++ cell bumpRegionCell ++ "(t3)",
               "addi t5, t5, " ++ show t,
               stWord ++ " t5, " ++ cell bumpRegionCell ++ "(t3)",
               ld ++ " t3, " ++ wd bumpSlabOwner ++ "(t4)",
               ld ++ " t5, " ++ wd bumpPoolAllocated ++ "(t3)",
               "addi t5, t5, " ++ show t,
               stWord ++ " t5, " ++ wd bumpPoolAllocated ++ "(t3)",
               "addi " ++ d ++ ", " ++ d ++ ", " ++ show (bcPrefix c - t) ]
          ++ (if bcPrefix c == 16 then ["li t5, " ++ show t, stWord ++ " t5, -16(" ++ d ++ ")"] else [])
          ++ [stWord ++ " t4, -8(" ++ d ++ ")"]
          ++ [stWord ++ " zero, " ++ show p ++ "(" ++ d ++ ")" | p <- [bcRaw c, bcRaw c + w .. t - bcPrefix c - w]]
          ++ [ "j " ++ done,
               refill ++ ":" ]
          ++ (case bumpRefill pools i of
                Just shared -> ["call " ++ local fn shared]
                Nothing -> ["li t3, " ++ show (bcRaw c),
                            "call " ++ Call.runtimeName Call.AllocSaveEntry,
                            "mv " ++ d ++ ", t3"])
          ++ [done ++ ":"]
    -- the counter is s11: one add and a branch, no hart read and no memory.
    -- A weight past addi's twelve bits goes through t4, the tick's scratch.
    tickN n = (if n <= 2047 then ["addi s11, s11, -" ++ show n] else ["li t4, " ++ show (min n 0x7fffffff), "sub s11, s11, t4"]) ++ ["bgtz s11, " ++ l FuelReady, ("call " ++ Call.runtimeName Call.FuelSaveEntry), l FuelReady ++ ":"]
    ew = if cfgWidth cfg == W32 then "32" else "64"
    go op ds us = case (op,ds,us) of
      (O.Common O.EntryStatic,[],[]) -> []
      (O.Common O.Params,_,[]) -> []
      (O.RV R.FrameLoad,[d],[OF ref 0]) -> memory ld (r d) "s0" (off ref)
      (O.RV R.FrameStore,[],[v,OF ref 0]) -> memory stWord (r v) "s0" (off ref)
      (O.Common O.BumpAlloc,[d],[OI raw]) | Just c <- bumpCellFor (cfgPolicy cfg) raw -> bump (r d) c
      (O.Common O.LoadSpill,[d],[n]) -> hart ++ memory ld (r d) "t3" (w*(1+num n))
      (O.Common O.StoreSpill,[],[v,n]) -> hart ++ memory stWord (r v) "t3" (w*(1+num n))
      (O.RV R.Literal,[d],[n]) -> ["li " ++ r d ++ ", " ++ show (num n)]
      -- a module's unit is assembled under .option pic: `la` of an external
      -- symbol goes through the GOT (interposable), a unit-local label stays
      -- PC-relative (`lla`), as the A64 module pass keeps local labels
      (O.RV R.Address,[d],[OAddr sym]) -> [(if cfgHart cfg == HartTlsIe && ".L" `isPrefixOf` addressName sym then "lla " else "la ") ++ r d ++ ", " ++ addressName sym]
      (O.RV R.Move,[d],[v]) -> ["mv " ++ r d ++ ", " ++ r v]
      (O.RV o,[d],[v,n]) | o `elem` [R.ShiftLeftImmediate,R.ShiftRightArithmeticImmediate,R.AndImmediate,R.OrImmediate,R.XorImmediate] -> [R.name o ++ " " ++ r d ++ ", " ++ r v ++ ", " ++ show (num n)]
      (O.RV o,[d],[a,b]) | o `elem` [R.Add,R.Subtract,R.Multiply,R.MultiplyHigh,R.Divide,R.And,R.Or,R.Xor,R.LessUnsigned,R.ShiftLeft,R.ShiftRight] -> [R.name o ++ " " ++ r d ++ ", " ++ r a ++ ", " ++ r b]
      (O.RV (R.Compare c),[d],[a,b]) -> integerCompare c d a b
      (O.RV o,[d],[base,n]) | o `elem` [R.Load64,R.Load32,R.LoadByte,R.LoadHalf,R.LoadUnsigned32] -> memory (R.name o) (r d) (r base) (num n)
      (O.RV o,[],[base,v,n]) | o `elem` [R.Store64,R.Store32,R.StoreHalf,R.StoreByte] -> memory (R.name o) (r v) (r base) (num n)
      (O.RV R.Fence,[],[]) -> ["fence iorw, iorw"]
      (O.RV R.BranchNonzero,[],[v,OL l'])
        | wideBranches -> ["beqz " ++ r v ++ ", 1f", blockJump l', "1:"]
        | otherwise -> ["bnez " ++ r v ++ ", " ++ local fn l']
      (O.RV R.Jump,[],[OL l']) -> [blockJump l']
      (O.Common O.JumpLoop,[],[OL l']) -> [blockJump l']
      (O.RV R.Call,_,OCode sym:_) -> ["call " ++ codeName sym]
      (O.Common O.TailJump,[],OCode sym:_) -> epilogue ++ ["tail " ++ codeName sym]
      (O.RV R.Ret,[],values) | not (null values) && length values <= 8 -> epilogue ++ ["ret"]
      (O.RV R.Push,[],[v]) -> ["addi sp, sp, -16", stWord ++ " " ++ r v ++ ", 0(sp)"]
      (O.RV R.ApplyN,[_],[n]) -> ["mv a2, sp", "li a1, " ++ show (num n)] ++ memory ld "a0" "sp" (16*num n) ++ [("call " ++ Call.runtimeName Call.ApplyEntry)] ++ adjust "sp" "sp" (16*(num n+1))
      (O.RV R.Panic,[],[OAddr sym]) -> ["la a0, " ++ addressName sym, ("call " ++ Call.runtimeName Call.PanicEntry)]
      (O.Common O.EntryCheckTick,[],us) -> hart ++ stack ++ tickN (tickWeightOf us)
      (O.Common O.EntryCheck,[],[]) -> hart ++ stack
      (O.Common O.EntryTick,[],us) -> tickN (tickWeightOf us)
      (O.Common O.TickN,[],us) -> tickN (tickWeightOf us)
      (O.RV R.VectorMax,[d],[]) -> ["vsetvli " ++ r d ++ ", x0, e" ++ ew ++ ", m1, ta, ma"]
      (O.RV R.VectorLanes,[d],[a,n,OI bound]) ->
        ["vsetvli t4, " ++ r n ++ ", e" ++ ew ++ ", m1, ta, ma", "vle" ++ ew ++ ".v v8, (" ++ r a ++ ")",
         "vredmax.vs v9, v8, v8", "vredmin.vs v10, v8, v8",
         "vmv.x.s t5, v9", "li t6, " ++ show bound, "slt " ++ r d ++ ", t5, t6",
         "vmv.x.s t5, v10", "li t6, " ++ show (negate bound), "slt t5, t6, t5",
         "and " ++ r d ++ ", " ++ r d ++ ", t5"]
      (O.RV R.VectorSum,[d],[acc]) -> ["vmv.s.x v9, x0", "vredsum.vs v9, v8, v9", "vmv.x.s t5, v9", "add " ++ r d ++ ", " ++ r acc ++ ", t5"]
      -- Floating-point leaves retain IEEE bits in the word ABI. The
      -- typed operation chooses width and predicate; rendering never parses it.
      (O.RV (R.TreeCompare width c),[d],[]) -> floatCompare width c d
      (O.RV (R.TreeLeaf width),[],[x,OI n]) -> ["fmv." ++ moveWidth width ++ ".x ft" ++ show n ++ ", " ++ r x]
      (O.RV (R.TreeOutput width),[d],[OI n]) -> ["fmv.x." ++ moveWidth width ++ " " ++ r d ++ ", ft" ++ show n]
      (O.RV (R.TreeNode width op),[],[OI n]) ->
        ["f" ++ O.floatName op ++ "." ++ suffix width ++ " ft" ++ show n ++ (if op == FSqrt then "" else ", ft" ++ show n) ++ ", ft" ++ show (n+1)]
      (O.RV R.IntToFloat,[d],[a,_]) -> ["fcvt.d.l ft0, " ++ r a,"fmv.x.d " ++ r d ++ ", ft0"]
      (O.RV (R.FloatBinary width op),[d],[a,b]) ->
        [moveIn width a "ft0",moveIn width b "ft1",
         "f" ++ O.floatName op ++ "." ++ suffix width ++ (if op == FSqrt then " ft0, ft1" else " ft0, ft0, ft1"),"fmv.x." ++ moveWidth width ++ " " ++ r d ++ ", ft0"]
      (O.RV (R.FloatCompare width c),[d],[a,b]) ->
        [moveIn width a "ft0",moveIn width b "ft1"] ++ floatCompare width c d
      _ -> error ("RV64 no render form " ++ show (op,ds,us))
    suffix O.Float64="d";suffix O.Float32="s"
    moveWidth O.Float64="d";moveWidth O.Float32="w"
    moveIn width a dest="fmv." ++ moveWidth width ++ ".x " ++ dest ++ ", " ++ r a
    floatCompare width c d=case c of
      Lt->cmp "flt" "ft0" "ft1";Gt->cmp "flt" "ft1" "ft0"
      Le->cmp "fle" "ft0" "ft1";Ge->cmp "fle" "ft1" "ft0"
      Eq->cmp "feq" "ft0" "ft1";Ne->cmp "feq" "ft0" "ft1" ++ ["xori " ++ r d ++ ", " ++ r d ++ ", 1"]
      where cmp op a b=[op ++ "." ++ suffix width ++ " " ++ r d ++ ", " ++ a ++ ", " ++ b]
    integerCompare c d a b=case c of
      Eq->equal "seqz";Ne->equal "snez"
      Lt->less a b False;Gt->less b a False;Le->less b a True;Ge->less a b True
      where
        equal op=["xor " ++ r d ++ ", " ++ r a ++ ", " ++ r b,op ++ " " ++ r d ++ ", " ++ r d]
        less x y invert=["slt " ++ r d ++ ", " ++ r x ++ ", " ++ r y] ++ ["xori " ++ r d ++ ", " ++ r d ++ ", 1" | invert]

local :: Fn -> Label -> String
local fn (Label l) = ".Ltir_" ++ mangleName (fnName fn) ++ "_" ++ l

-- RV assembler pseudos may expand to several instructions. Count a safe
-- unrelaxed maximum, so linker relaxation can only lower this bound.
instructionCost :: [String] -> Int
instructionCost = sum . map cost
  where
    cost line = case words line of
      [] -> 0
      (op:_) | last line == ':' -> 0
             | op `elem` ["call", "tail", "la", "jump"] -> 2
             | op == "li" -> 8 -- any signed 64-bit constant
             | otherwise -> 1

wordBytes :: RVConfig -> Int
wordBytes cfg = widthBits (cfgWidth cfg) `div` 8

-- Helpers

data RVSelCtx = RVSelCtx
  { rvCfg :: RVConfig,
    rvFn :: Fn,
    rvWordBytes :: Integer,
    rvMinSmall :: Integer,
    rvLoadWord :: R.Opcode,
    rvStoreWord :: R.Opcode,
    rvFacts :: Select.SelectFacts,
    rvIntSource :: VId -> Maybe (S.Set Int) -- see intSources
  }

rvRawOf :: RVSelCtx -> VId -> Maybe VId
rvRawOf ctx v = M.lookup v (Select.sfTagSrc (rvFacts ctx))

rvConstOf :: RVSelCtx -> VId -> Maybe Integer
rvConstOf ctx v = rvRawOf ctx v >>= \u -> M.lookup u (Select.sfConsts (rvFacts ctx))

rvRawV :: RVSelCtx -> VId -> S VReg
rvRawV ctx u = case M.lookup u (Select.sfConsts (rvFacts ctx)) of
  Just n -> do t <- fresh; li t n; pure t
  Nothing -> pure (vreg u)

rvTaggedV :: RVSelCtx -> VId -> S VReg
rvTaggedV ctx v = case rvRawOf ctx v of
  Just u | S.member v (Select.sfLazyTags (rvFacts ctx)) -> case M.lookup u (Select.sfConsts (rvFacts ctx)) of
    Just n -> do t <- fresh; li t (2 * n + 1); pure t
    Nothing -> boxed (vreg u)
  _ -> pure (vreg v)

rvArithSmall :: RVSelCtx -> ArithOp -> VReg -> Maybe VId -> Maybe VId -> VId -> VId -> S ()
rvArithSmall ctx op d ma mb a b = do
  slow <- freshLabel; done <- freshLabel
  case [v | (v, Nothing) <- [(a, ma), (b, mb)]] of
    [v] -> do
      bit <- fresh; badTag <- fresh
      ri R.AndImmediate bit (vreg v) 1
      ri R.XorImmediate badTag bit 1
      branch badTag slow
    _ -> pure ()
  let rawSide v m = case m of
        Just u -> rvRawV ctx u
        Nothing -> do x <- fresh; ri R.ShiftRightArithmeticImmediate x (vreg v) 1; pure x
  xa <- rawSide a ma
  yb <- rawSide b mb
  result <- fresh
  -- A known divisor of magnitude >= 2 cannot overflow a small
  -- quotient. Correct truncation only when the remainder has the
  -- opposite sign to the divisor. Keep the normal bigint edge.
  case (op,rvConstOf ctx b) of
    (Div,Just k) | abs k >= 2 -> do
      q <- fresh; p <- fresh; r <- fresh; z <- fresh; adjust <- fresh
      rr R.Divide q xa yb
      rr R.Multiply p q yb
      rr R.Subtract r xa p
      li z 0
      if k > 0 then rr (R.Compare Lt) adjust r z else rr (R.Compare Lt) adjust z r
      rr R.Subtract result q adjust
    _ -> exactSmall (rvWordBytes ctx) op result xa yb slow slow
  sh <- fresh
  ri R.ShiftLeftImmediate sh result 1
  ri R.OrImmediate d sh 1
  jump done
  markRare (arithRare op) ("fpr_prim_fn_" ++ mangleName (arithSymbol op)) slow
  ta <- rvTaggedV ctx a
  tb <- rvTaggedV ctx b
  call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (arithSymbol op))) Calling.RuntimeCall [ta, tb] (Just d) False
  mark done

rvAddConst :: RVSelCtx -> VReg -> VReg -> Integer -> VId -> VId -> ArithOp -> S ()
rvAddConst ctx d x delta oa ob op = do
  slow <- freshLabel; done <- freshLabel
  bit <- fresh; badTag <- fresh
  ri R.AndImmediate bit x 1
  ri R.XorImmediate badTag bit 1
  branch badTag slow
  t <- fresh
  if delta == 0
    then emit (plain (O.RV R.Move) [anyV t] [anyV x])
    else do
      dv <- fresh; li dv delta
      rr R.Add t x dv
      bad <- fresh
      rr (R.Compare (if delta > 0 then Lt else Gt)) bad t x
      branch bad slow
  emit (plain (O.RV R.Move) [anyV d] [anyV t])
  jump done
  markRare (arithRare op) ("fpr_prim_fn_" ++ mangleName (arithSymbol op)) slow
  ta <- rvTaggedV ctx oa
  tb <- rvTaggedV ctx ob
  call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (arithSymbol op))) Calling.RuntimeCall [ta, tb] (Just d) False
  mark done

rvSelectBlock :: RVSelCtx -> Block -> S ()
rvSelectBlock ctx b = do
  mark (label (bId b))
  let cfg = rvCfg ctx
      isEntry = bId b == fnEntry (rvFn ctx)
      tagOnlyConsts = Select.sfTagOnlyConsts (rvFacts ctx)
      lazyTags = Select.sfLazyTags (rvFacts ctx)
  (checks, rest) <- lift (planBlockEntry (cfgPolicy cfg) isEntry (bInstrs b))
  case checks of
    Just obligations -> entry obligations
    Nothing -> when isEntry (emit (plain (O.Common O.EntryStatic) [] []))
  let run (Instr d (OCallProduct c as) : following) = do
        (results, more) <- either (lift . Left) pure (productCallResults c d following)
        callProduct (calleeSym c) (Calling.calleeCall (cfgPolicy cfg) c) (map vreg as) (map vreg results)
        run more
      run (Instr (Just (v, _)) (OConstInt _) : more) | S.member v tagOnlyConsts = run more
      run (Instr (Just (v, _)) (OTag _) : more) | S.member v lazyTags = run more
      run (i : more) = rvSelectInstr ctx i >> run more
      run [] = pure ()
  run rest
  rvSelectTerminator ctx b

rvMakeCell :: RVSelCtx -> VReg -> Int -> Int -> [VId] -> S ()
rvMakeCell ctx dest tid variant fields = do
  let cfg = rvCfg ctx
      w = rvWordBytes ctx
      raw = 8 + w * fromIntegral (length fields)
  case bumpCellFor (cfgPolicy cfg) raw of
    Just _ | (bumpAllocates (cfgPolicy cfg) && cfgWidth cfg == W64 && cfgHart cfg `elem` [HartTls, HartTlsIe])
          || (polBumpAlloc (cfgPolicy cfg) && cfgWidth cfg == W32 && polProfile (cfgPolicy cfg) == Rv32 && cfgHart cfg == HartTp) -> do
      l <- freshLabel
      emit (Protocol.selectProtocol Calling.RiscV ((plain (O.Common O.BumpAlloc) [anyV dest] [OI raw]) {siAnnotation = EntryLabels l}))
    _ -> do
      size <- fresh; li size raw
      if polProfile (cfgPolicy cfg) == BuiltinArc then do
        count <- fresh; li count (fromIntegral (length fields))
        call (CodeSymbol "fpr_builtin_alloc_adt") Calling.RuntimeCall [size, count] (Just dest) False
      else call (CodeSymbol "fpr_alloc") Calling.RuntimeCall [size] (Just dest) False
  hdr <- fresh; li hdr (fromIntegral tid); storeAt R.Store32 dest hdr 0
  hdrVariant <- fresh; li hdrVariant (fromIntegral variant); storeAt R.Store32 dest hdrVariant 4
  forM_ (zip [0..] fields) $ \(n, v) -> storeAt (rvStoreWord ctx) dest (vreg v) (8 + w * n)

rvSelectInstr :: RVSelCtx -> Instr -> S ()
rvSelectInstr ctx (Instr result op) = case op of
  OStore _ a n v -> storeAt (rvStoreWord ctx) (vreg a) (vreg v) (fromIntegral n)
  OSetField index obj val -> storeAt (rvStoreWord ctx) (vreg obj) (vreg val) (8 + rvWordBytes ctx * fromIntegral index)
  OStackCheck -> lift (Left "RV64: misplaced stack check")
  OSafepoint -> entry Protocol.FuelOnly
  OSafepointN n -> freshLabel >>= emit . Protocol.countedTickInstruction Calling.RiscV n
  OSimdPair {} -> lift (Left "a NEON pair on RISC-V")
  _ -> case result of
    Nothing -> lift (Left "compiler error: RV64 instruction lacks result")
    Just (v, _) -> rvSelectValue ctx (vreg v) op

rvSelectValue :: RVSelCtx -> VReg -> Op -> S ()
rvSelectValue ctx d = \case
  OAddress v -> emit (plain (O.RV R.Move) [anyV d] [anyV (vreg v)])
  OWordOfInt v -> emit (plain (O.RV R.Move) [anyV d] [anyV (vreg v)])
  OIntOfWord _ _ v -> emit (plain (O.RV R.Move) [anyV d] [anyV (vreg v)])
  OVectorView {} -> lift (Left "internal: a vector view reached selection unexpanded")
  OIndex a i -> do
    offset <- fresh
    ri R.ShiftLeftImmediate offset (vreg i) (if cfgWidth (rvCfg ctx) == W32 then 2 else 3)
    rr R.Add d (vreg a) offset
  OIndexByte a i -> rr R.Add d (vreg a) (vreg i)
  OLoad _ a n -> loadAt (rvLoadWord ctx) d (vreg a) (fromIntegral n)
  OLoadByte a n -> loadAt R.LoadByte d (vreg a) (fromIntegral n)
  OStore {} -> lift (Left "compiler error: a store has a result")
  OSetField {} -> lift (Left "compiler error: a field store has a result")
  OConstInt n -> li d n
  OHartCell j -> emit ((plain (O.Common O.LoadSpill) [anyV d] [OI (fromIntegral j)]) {siImplicitDefs = map p ["t3","t4"]})
  ORegionRoom mark -> do
    clock <- fresh; used <- fresh; scaled <- fresh; limit <- fresh; untagged <- fresh
    emit ((plain (O.Common O.LoadSpill) [anyV clock] [OI 58]) {siImplicitDefs = map p ["t3","t4"]})
    ri R.ShiftRightArithmeticImmediate untagged (vreg mark) 1 -- the mark is a tagged Int
    rr R.Subtract used clock untagged
    ri R.ShiftLeftImmediate scaled used 3
    li limit (65536 * 8)
    rr R.LessUnsigned d scaled limit
  OBits n -> li d n
  ONullary t v -> case immediateNullary t v of
    Just imm -> li d imm
    Nothing -> do
      modify (\s -> s {nulls = S.insert (t, v) (nulls s)})
      address d (StaticObject (".Lnul_" ++ show t ++ "_" ++ show v))
  OString s -> modify (\st -> st {strings = S.insert s (strings st)}) >> address d (StaticObject (stringLabel s))
  OBigInt n -> modify (\st -> st {bigInts = S.insert n (bigInts st)}) >> address d (StaticObject (bigIntLabel n))
  OBoxedFloat width bits -> do
    unless (cfgWidth (rvCfg ctx) == W32) (lift (Left "boxed float constants require RV32"))
    modify (\st -> st {boxedFloats = S.insert (width, bits) (boxedFloats st)})
    address d (StaticObject (boxedFloatLabel width bits))
  OSymbol s -> address d (ExternalAddress s)
  OFunValue n -> address d (StaticObject ("fpr_obj_" ++ mangleName n))
  OTag v | Just n <- M.lookup v (Select.sfConsts (rvFacts ctx)) -> li d (2 * n + 1)
  OTag v -> do t <- fresh; ri R.ShiftLeftImmediate t (vreg v) 1; ri R.OrImmediate d t 1
  OUntag v -> ri R.ShiftRightArithmeticImmediate d (vreg v) 1
  OSarImm v k -> ri R.ShiftRightArithmeticImmediate d (vreg v) (toInteger k)
  OShlImm v k -> ri R.ShiftLeftImmediate d (vreg v) (toInteger k)
  ONot v -> ri R.XorImmediate d (vreg v) 1
  OIsInt v -> ri R.AndImmediate d (vreg v) 1
  OTruth v -> ri R.ShiftRightArithmeticImmediate d (vreg v) 8
  OBoolOf v -> do
    sh <- fresh
    ri R.ShiftLeftImmediate sh (vreg v) 8
    ri R.OrImmediate d sh 10
  OTagTest t variant v -> rvSelectTagTest d t variant v
  OVariantTest t variant v -> rvSelectVariantTest (rvCfg ctx) d t variant v
  OVariantOf t v -> rvSelectVariantOf d t v
  OMake tid variant fields -> rvMakeCell ctx d tid variant fields
  OReuse _ _ root fs -> do
    forM_ (zip [0..] fs) $ \(n, v) -> storeAt (rvStoreWord ctx) (vreg root) (vreg v) (8 + rvWordBytes ctx * n)
    emit (plain (O.RV R.Move) [anyV d] [anyV (vreg root)])
  OField n v -> loadAt (rvLoadWord ctx) d (vreg v) (8 + rvWordBytes ctx * fromIntegral n)
  OStrLen s -> do t <- fresh; call (CodeSymbol (halCallSymbol "String.len" 1)) Calling.RuntimeCall [vreg s] (Just t) False; ri R.ShiftRightArithmeticImmediate d t 1
  OCharAt s n -> do i <- boxed (vreg n); t <- fresh; call (CodeSymbol (halCallSymbol "String.at" 2)) Calling.RuntimeCall [vreg s, i] (Just t) False; ri R.ShiftRightArithmeticImmediate d t 1
  OKernelArith op a b -> arith (rvWordBytes ctx) True op d (vreg a) (vreg b)
  OArith op a b -> arith (rvWordBytes ctx) False op d (vreg a) (vreg b)
  OSmallWord v -> do
    twice <- fresh; back <- fresh
    ri R.ShiftLeftImmediate twice (vreg v) 1
    ri R.ShiftRightArithmeticImmediate back twice 1
    rr (R.Compare Eq) d back (vreg v)
  OArithFits op a b -> arithFits (rvWordBytes ctx) op d (vreg a) (vreg b)
  OArithVal op a b | Just ua <- rvRawOf ctx a, Just ub <- rvRawOf ctx b -> rvArithSmall ctx op d (Just ua) (Just ub) a b
  OArithVal Add a b | Just k <- rvConstOf ctx b -> rvAddConst ctx d (vreg a) (2 * k) a b Add
  OArithVal Add a b | Just k <- rvConstOf ctx a -> rvAddConst ctx d (vreg b) (2 * k) a b Add
  OArithVal Sub a b | Just k <- rvConstOf ctx b, k /= rvMinSmall ctx -> rvAddConst ctx d (vreg a) (negate (2 * k)) a b Sub
  OArithVal op a b | Just ua <- rvRawOf ctx a -> rvArithSmall ctx op d (Just ua) Nothing a b
  OArithVal op a b | Just ub <- rvRawOf ctx b -> rvArithSmall ctx op d Nothing (Just ub) a b
  OArithVal op a b -> arithVal (rvWordBytes ctx) op d (vreg a) (vreg b)
  -- the difference-bound proof removed the overflow check: a plain
  -- instruction where the checked form keeps the C primitive; Mul/Div
  -- keep the call (the pass produces only Add/Sub)
  OArithU Add a b -> rr R.Add d (vreg a) (vreg b)
  OArithU Sub a b -> rr R.Subtract d (vreg a) (vreg b)
  OArithU op a b -> do
    x <- boxed (vreg a); y <- boxed (vreg b); t <- fresh
    let entryName = "fpr_prim_fn_" ++ mangleName (arithSymbol op)
    when (op == Mul) (modify (\s -> s {smallCalls = entryName : smallCalls s}))
    call (CodeSymbol entryName) Calling.RuntimeCall [x, y] (Just t) False
    ri R.ShiftRightArithmeticImmediate d t 1
  OBit op a b -> rr (bitRV op) d (vreg a) (vreg b)
  OBitVal op a b -> rvSelectBitVal ctx d op a b
  OI64Arith op a b -> rr (case op of Add -> R.Add; Sub -> R.Subtract; _ -> R.Multiply) d (vreg a) (vreg b)
  OI64Bit op a b -> rr (case op of BAnd -> R.And; BOr -> R.Or; BXor -> R.Xor) d (vreg a) (vreg b)
  OI64Cmp op a b -> rr (R.Compare op) d (vreg a) (vreg b)
  OFloatBin o a b -> rr (R.FloatBinary O.Float64 o) d (vreg a) (vreg b)
  OFloatOfInt a -> rr R.IntToFloat d (vreg a) (vreg a)
  OFloatCmp o a b -> rr (R.FloatCompare O.Float64 o) d (vreg a) (vreg b)
  OFloat32Bin o a b -> rr (R.FloatBinary O.Float32 o) d (vreg a) (vreg b)
  OFloatCmpTree o x y -> rvSelectFloatCmpTree O.Float64 d o x y
  OFloat32CmpTree o x y -> rvSelectFloatCmpTree O.Float32 d o x y
  OFloatTree t -> rvSelectFloatTree O.Float64 d t
  OFloat32Tree t -> rvSelectFloatTree O.Float32 d t
  OFloat32Cmp o a b -> rr (R.FloatCompare O.Float32 o) d (vreg a) (vreg b)
  -- RISC-V V: v8 the lanes, v9/v10 reductions; t4..t6 scratch (declared)
  ORvvVlMax -> emit (plain (O.RV R.VectorMax) [anyV d] [])
  ORvvLanes a n -> emit ((plain (O.RV R.VectorLanes) [anyV d] [anyV (vreg a), anyV (vreg n), OI (rvvLaneBound (cfgWidth (rvCfg ctx)))]) {siImplicitDefs = map p ["t4","t5","t6"]})
  ORvvSumLoaded acc -> emit ((plain (O.RV R.VectorSum) [anyV d] [anyV (vreg acc)]) {siImplicitDefs = [p "t5"]})
  OShift op a b -> do
    x <- boxed (vreg a); y <- boxed (vreg b); t <- fresh
    call (CodeSymbol (halCallSymbol (shiftName op) 2)) Calling.RuntimeCall [x, y] (Just t) False
    ri R.ShiftRightArithmeticImmediate d t 1
  OCmp op a b -> rr (R.Compare op) d (vreg a) (vreg b)
  OCmpVal op a b -> rvSelectCmpVal ctx d op a b
  OEqVal eq a b -> rvSelectEqVal ctx d eq a b
  OCall c vs -> do
    inlined <- rvRawAdapter (rvCfg ctx) c (map vreg vs) d
    unless inlined (call (calleeSym c) (Calling.calleeCall (cfgPolicy (rvCfg ctx)) c) (map vreg vs) (Just d) False)
  OCallProduct _ _ -> lift (Left "internal: a product call outside its result packet")
  OResult _ -> lift (Left "internal: a product word without its call")
  OApply f vs -> do
    forM_ (f : vs) $ \v -> emit (Protocol.selectProtocol Calling.RiscV (plain (O.RV R.Push) [] [anyV (vreg v)]))
    emit (Protocol.selectProtocol Calling.RiscV
      (plain (O.RV R.ApplyN) [fixed d (p "a0")] [OI (fromIntegral (length vs))]))
  op -> lift (Left ("compiler error: RV64 value " ++ show op))

rvSelectTagTest :: VReg -> Int -> Int -> VId -> S ()
rvSelectTagTest d t variant v
  | Just imm <- immediateNullary t variant = do
      want <- fresh; li want imm; rr (R.Compare Eq) d (vreg v) want
  | otherwise = do
      miss <- freshLabel; done <- freshLabel
      bit <- fresh; ri R.AndImmediate bit (vreg v) 7; branch bit miss
      actual <- fresh; want <- fresh; bad <- fresh
      loadAt R.Load32 actual (vreg v) 0; li want (fromIntegral t); rr (R.Compare Ne) bad actual want; branch bad miss
      loadAt R.Load32 actual (vreg v) 4; li want (fromIntegral variant); rr (R.Compare Eq) d actual want; jump done
      mark miss; li d 0; mark done

rvSelectVariantTest :: RVConfig -> VReg -> Int -> Int -> VId -> S ()
rvSelectVariantTest cfg d t variant v
  | Just imm <- immediateNullary t variant = do
      want <- fresh; li want imm; rr (R.Compare Eq) d (vreg v) want
  | otherwise = do
      -- OTagTest's answer; RV64 compares the whole header word at once
      miss <- freshLabel; done <- freshLabel
      bit <- fresh; ri R.AndImmediate bit (vreg v) 7; branch bit miss
      if cfgWidth cfg == W64
        then do
          hdr <- fresh; want <- fresh
          loadAt R.Load64 hdr (vreg v) 0; li want (headerWord t variant); rr (R.Compare Eq) d hdr want
        else do
          actual <- fresh; want <- fresh; bad <- fresh
          loadAt R.Load32 actual (vreg v) 0; li want (fromIntegral t); rr (R.Compare Ne) bad actual want; branch bad miss
          loadAt R.Load32 actual (vreg v) 4; li want (fromIntegral variant); rr (R.Compare Eq) d actual want
      jump done
      mark miss; li d 0; mark done

rvSelectVariantOf :: VReg -> Int -> VId -> S ()
rvSelectVariantOf d t v = do
  miss <- freshLabel; done <- freshLabel
  bit <- fresh; ri R.AndImmediate bit (vreg v) 7; branch bit miss
  actual <- fresh; want <- fresh; bad <- fresh
  loadAt R.Load32 actual (vreg v) 0; li want (fromIntegral t); rr (R.Compare Ne) bad actual want; branch bad miss
  loadAt R.Load32 d (vreg v) 4; jump done
  mark miss; li d (-1); mark done

-- exact Int band/bor/bxor: both small, or one small, or a tag test and a
-- T_BIGINT slow path through fpr_g_band/bor/bxor_call2
rvSelectBitVal :: RVSelCtx -> VReg -> BitOp -> VId -> VId -> S ()
rvSelectBitVal ctx d op a b
  -- For tagged integers the low tag survives a tagged AND mask.
  | BAnd <- op, Just mask <- rvConstOf ctx b, mask >= 0, mask <= 1023,
    Nothing <- rvRawOf ctx a = do
      slow <- freshLabel; done <- freshLabel
      bit <- fresh; badTag <- fresh
      ri R.AndImmediate bit (vreg a) 1
      ri R.XorImmediate badTag bit 1
      branch badTag slow
      ri R.AndImmediate d (vreg a) (2*mask+1)
      jump done
      markRare IntNotSmall (halCallSymbol (bitName op) 2) slow
      tb <- rvTaggedV ctx b
      call (CodeSymbol (halCallSymbol (bitName op) 2)) Calling.RuntimeCall [vreg a,tb] (Just d) False
      mark done
  | Just ua <- rvRawOf ctx a, Just ub <- rvRawOf ctx b = do
      xa <- rvRawV ctx ua; xb <- rvRawV ctx ub
      t <- fresh; sh <- fresh
      rr (bitRV op) t xa xb
      ri R.ShiftLeftImmediate sh t 1
      ri R.OrImmediate d sh 1
  | isJust (rvRawOf ctx a) || isJust (rvRawOf ctx b) = do
      slow <- freshLabel; done <- freshLabel
      let other = if isJust (rvRawOf ctx a) then b else a
      bit <- fresh; badTag <- fresh
      ri R.AndImmediate bit (vreg other) 1
      ri R.XorImmediate badTag bit 1
      branch badTag slow
      xo <- fresh
      ri R.ShiftRightArithmeticImmediate xo (vreg other) 1
      let side v = maybe (pure xo) (rvRawV ctx) (rvRawOf ctx v)
      sa <- side a; sb <- side b
      t <- fresh; sh <- fresh
      rr (bitRV op) t sa sb
      ri R.ShiftLeftImmediate sh t 1
      ri R.OrImmediate d sh 1
      jump done
      markRare IntNotSmall (halCallSymbol (bitName op) 2) slow
      ta <- rvTaggedV ctx a; tb <- rvTaggedV ctx b
      call (CodeSymbol (halCallSymbol (bitName op) 2)) Calling.RuntimeCall [ta, tb] (Just d) False
      mark done
  | otherwise = do
      slow <- freshLabel; done <- freshLabel
      both <- fresh; bit <- fresh; badTag <- fresh
      xa <- fresh; yb <- fresh; t <- fresh; sh <- fresh
      rr R.And both (vreg a) (vreg b)
      ri R.AndImmediate bit both 1
      ri R.XorImmediate badTag bit 1
      branch badTag slow
      ri R.ShiftRightArithmeticImmediate xa (vreg a) 1
      ri R.ShiftRightArithmeticImmediate yb (vreg b) 1
      rr (bitRV op) t xa yb
      ri R.ShiftLeftImmediate sh t 1
      ri R.OrImmediate d sh 1
      jump done
      markRare IntNotSmall (halCallSymbol (bitName op) 2) slow
      call (CodeSymbol (halCallSymbol (bitName op) 2)) Calling.RuntimeCall [vreg a, vreg b] (Just d) False
      mark done

rvSelectCmpVal :: RVSelCtx -> VReg -> CmpOp -> VId -> VId -> S ()
rvSelectCmpVal ctx d op a b
  | Just ua <- rvRawOf ctx a, Just ub <- rvRawOf ctx b = do
      xa <- rvRawV ctx ua; xb <- rvRawV ctx ub
      rr (R.Compare op) d xa xb
  | isJust (rvRawOf ctx a) || isJust (rvRawOf ctx b) = do
      slow <- freshLabel; done <- freshLabel
      let other = if isJust (rvRawOf ctx a) then b else a
      bit <- fresh; badTag <- fresh
      ri R.AndImmediate bit (vreg other) 1
      ri R.XorImmediate badTag bit 1
      branch badTag slow
      xo <- fresh
      ri R.ShiftRightArithmeticImmediate xo (vreg other) 1
      let side v = maybe (pure xo) (rvRawV ctx) (rvRawOf ctx v)
      sa <- side a; sb <- side b
      rr (R.Compare op) d sa sb
      jump done
      markRare IntNotSmall ("fpr_prim_fn_" ++ mangleName (cmpSym op)) slow
      ta <- rvTaggedV ctx a; tb <- rvTaggedV ctx b; t <- fresh
      call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (cmpSym op))) Calling.RuntimeCall [ta, tb] (Just t) False
      ri R.ShiftRightArithmeticImmediate d t 8
      mark done
  | otherwise = do
      slow <- freshLabel; done <- freshLabel
      both <- fresh; bit <- fresh; badTag <- fresh
      rr R.And both (vreg a) (vreg b)
      ri R.AndImmediate bit both 1
      ri R.XorImmediate badTag bit 1
      branch badTag slow
      rr (R.Compare op) d (vreg a) (vreg b)
      jump done
      markRare IntNotSmall ("fpr_prim_fn_" ++ mangleName (cmpSym op)) slow
      t <- fresh
      call (CodeSymbol ("fpr_prim_fn_" ++ mangleName (cmpSym op))) Calling.RuntimeCall [vreg a, vreg b] (Just t) False
      ri R.ShiftRightArithmeticImmediate d t 8
      mark done

rvSelectEqVal :: RVSelCtx -> VReg -> Bool -> VId -> VId -> S ()
rvSelectEqVal ctx d eq a b
  | Just ua <- rvRawOf ctx a, Just ub <- rvRawOf ctx b = do
      xa <- rvRawV ctx ua; xb <- rvRawV ctx ub
      rr (R.Compare (if eq then Eq else Ne)) d xa xb
  | isJust (rvRawOf ctx a) || isJust (rvRawOf ctx b) = do
      ta <- rvTaggedV ctx a; tb <- rvTaggedV ctx b
      rr (R.Compare (if eq then Eq else Ne)) d ta tb
  | otherwise = do
      slow <- freshLabel; done <- freshLabel
      both <- fresh; bit <- fresh; badTag <- fresh
      rr R.And both (vreg a) (vreg b)
      ri R.AndImmediate bit both 1
      ri R.XorImmediate badTag bit 1
      branch badTag slow
      rr (R.Compare (if eq then Eq else Ne)) d (vreg a) (vreg b)
      jump done
      -- == is for every type: a slow path on two values not known to be
      -- Ints is the ordinary path of another type
      let entryName = "fpr_prim_fn_" ++ mangleName (if eq then "==" else "!=")
      case S.union <$> rvIntSource ctx a <*> rvIntSource ctx b of
        Just params -> markRare (EqNotSmall (S.toList params)) entryName slow
        Nothing -> mark slow
      t <- fresh
      call (CodeSymbol entryName) Calling.RuntimeCall [vreg a, vreg b] (Just t) False
      ri R.ShiftRightArithmeticImmediate d t 8
      mark done

rvSelectFloatCmpTree :: O.Width -> VReg -> CmpOp -> FloatTree -> FloatTree -> S ()
rvSelectFloatCmpTree w d o x y = do
  forM_ (ftreeScheduleAt 0 x ++ ftreeScheduleAt 1 y) $ \case
    FSLeaf v n -> emit (plain (O.RV (R.TreeLeaf w)) [] [anyV (vreg v), OI (fromIntegral n)])
    FSNode f n -> emit (plain (O.RV (R.TreeNode w f)) [] [OI (fromIntegral n)])
  emit (plain (O.RV (R.TreeCompare w o)) [anyV d] [])

rvSelectFloatTree :: O.Width -> VReg -> FloatTree -> S ()
rvSelectFloatTree w d t = do
  let (steps, root) = ftreeSchedule t
  forM_ steps $ \step -> case step of
    FSLeaf v n -> emit (plain (O.RV (R.TreeLeaf w)) [] [anyV (vreg v), OI (fromIntegral n)])
    FSNode o n -> emit (plain (O.RV (R.TreeNode w o)) [] [OI (fromIntegral n)])
  emit (plain (O.RV (R.TreeOutput w)) [anyV d] [OI (fromIntegral root)])

rvTargetParams :: Fn -> BId -> [VReg]
rvTargetParams fn bid = [vreg v | b <- fnBlocks fn, bId b == bid, (v, _) <- bParams b]

rvEdge :: Fn -> BId -> [VId] -> S ()
rvEdge fn bid vs = parallel (zip (rvTargetParams fn bid) (map vreg vs)) >> jump (label bid)

rvSelectTerminator :: RVSelCtx -> Block -> S ()
rvSelectTerminator ctx b = case bTerm b of
  TRet v -> emit ((plain (O.RV R.Ret) [] [fixed (vreg v) (p "a0")]) {siImplicitDefs = map p ["sp","s0","ra","t3"], siControl = Return})
  TRetProduct vs -> do
    places <- lift (Calling.resultPlaces Calling.RiscV (FprCall NoFuel) (ProductResult (length vs)))
    emit ((plain (O.RV R.Ret) [] (zipWith fixed (map vreg vs) places)) {siImplicitDefs = map p ["sp","s0","ra","t3"], siControl = Return})
  TBr bid vs
    | bid == fnEntry (rvFn ctx) -> call (CodeSymbol (functionSymbol (fnName (rvFn ctx)))) (Calling.nativeCall (cfgPolicy (rvCfg ctx))) (map vreg vs) Nothing True
    | otherwise -> rvEdge (rvFn ctx) bid vs
  TCondBr v yes ys no ns -> do l <- freshLabel; branch (vreg v) l; rvEdge (rvFn ctx) no ns; mark l; rvEdge (rvFn ctx) yes ys
  TTailCall c vs -> do
    d <- fresh
    inlined <- rvRawAdapter (rvCfg ctx) c (map vreg vs) d
    if inlined then emit ((plain (O.RV R.Ret) [] [fixed d (p "a0")]) {siImplicitDefs = map p ["sp","s0","ra","t3"], siControl = Return})
    else call (calleeSym c) (Calling.calleeCall (cfgPolicy (rvCfg ctx)) c) (map vreg vs) Nothing True
  TUnreachable s -> do
    modify (\st -> st {strings = S.insert s (strings st)})
    emit (Protocol.selectProtocol Calling.RiscV (plain (O.RV R.Panic) [] [OAddr (StaticObject (stringLabel s))]))

-- The ARC representation pass has proved Word/Addr are raw bits and
-- Ints tagged. These non-owning adapters can be selected directly.
-- Memory and shift guards call the audited adapter with the original
-- arguments on failure, preserving its diagnostic and volatile behavior.
-- Managed operands retain their consuming calls. Tagged immediates
-- need no retain/release, exactly as both builtin heaps specify.
rvRawAdapter :: RVConfig -> Callee -> [VReg] -> VReg -> S Bool
rvRawAdapter cfg c vs d
  | not (isForeign c) = pure False
  -- Only the validated raw-word-v1 library supplies these RV32 operands.
  -- These operands are all 32 bits, with no managed integer tag.
  | polProfile (cfgPolicy cfg) == BuiltinWord32, [a,b] <- vs,
    Just op <- lookup (calleeName c) [("$arc.I32add", R.Add), ("$arc.I32sub", R.Subtract),
                                      ("$arc.I32and", R.And), ("$arc.I32or", R.Or), ("$arc.I32xor", R.Xor)]
    = rr op d a b >> pure True
  | polProfile (cfgPolicy cfg) /= BuiltinArc = pure False
  | cfgWidth cfg == W64, Just adapter <- Scalar.scalarAdapter c (length vs) = rvScalarAdapter d adapter vs >> pure True
  | otherwise = case (calleeName c, vs) of
      (n, [a]) | n `elem` ["$arc.retain", "$arc.release"] -> yes (guarded (\slow -> do
        bit <- fresh; ri R.AndImmediate bit a 7; z <- fresh; li z 0; isPtr <- fresh; rr (R.Compare Eq) isPtr bit z; branch isPtr slow) $
          if n == "$arc.retain" then emit (plain (O.RV R.Move) [anyV d] [anyV a]) else li d 2)
      (n, [a, b]) | Just op <- M.lookup n intBinary -> yes (do
        result <- fresh
        guarded (checkedTaggedArith (toInteger (wordBytes cfg)) op result a b) (rvTagged result d))
      (n, [a, b]) | n `elem` ["$arc.eq", "$arc.ne"] -> yes (guarded (\slow -> do
        both <- fresh; ri R.AndImmediate both a 1; bit <- fresh; ri R.AndImmediate bit b 1
        rr R.And both both bit; bad <- fresh; ri R.XorImmediate bad both 1; branch bad slow) $ do
          t <- fresh; rr (R.Compare (if n == "$arc.eq" then Eq else Ne)) t a b; rvBool d t)
      (n, [a, b]) | n `elem` ["$arc.I64shl", "$arc.I64shrU", "$arc.I64setBit", "$arc.I64clearBit", "$arc.I64testBit"] -> yes (do
        count <- fresh; ri R.ShiftRightArithmeticImmediate count b 1
        guarded (\slow -> do limit <- fresh; li limit 64; valid <- fresh; rr R.LessUnsigned valid count limit; bad <- fresh; ri R.XorImmediate bad valid 1; branch bad slow) $ case n of
          "$arc.I64shl" -> rr R.ShiftLeft d a count
          "$arc.I64shrU" -> rr R.ShiftRight d a count
          "$arc.I64testBit" -> do t <- fresh; rr R.ShiftRight t a count; ri R.AndImmediate t t 1; rvBool d t
          _ -> do one <- fresh; li one 1; mask <- fresh; rr R.ShiftLeft mask one count
                  if n == "$arc.I64clearBit" then ri R.XorImmediate mask mask (-1) >> rr R.And d a mask else rr R.Or d a mask)
      (n, [a]) | Just (op, alignment, small) <- M.lookup n reads -> yes (memoryGuard a alignment $ do
        if small then do t <- fresh; loadAt op t a 0; rvTagged t d else loadAt op d a 0)
      (n, [a, b]) | Just (op, alignment, small) <- M.lookup n writes -> yes (memoryGuard a alignment $ do
        v <- if small then do t <- fresh; ri R.ShiftRightArithmeticImmediate t b 1; pure t else pure b
        storeAt op a v 0; li d 2)
      -- the low 32 bits of an Int: a bignum takes the adapter
      ("$arc.I32truncN", [a]) -> yes (guarded (\slow -> do
        bit <- fresh; ri R.AndImmediate bit a 1; big <- fresh; ri R.XorImmediate big bit 1; branch big slow) (rvWrap32 d a))
      ("$arc.memfence", [_]) -> yes (emit (plain (O.RV R.Fence) [] []) >> li d 2)
      _ -> pure False
  where
    yes action = action >> pure True
    guarded check body = do
      slow <- freshLabel; done <- freshLabel
      check slow; body; jump done; mark slow
      call (calleeSym c) Calling.RuntimeCall vs (Just d) False; mark done
    -- Every byte address is aligned. Emitting even an unreachable slow
    -- call requires a nonexistent adapter when this is a RAW library
    -- linked into the hosted runtime (machine/virt/rawunit.c).
    memoryGuard _ 0 body = body
    memoryGuard a mask body = guarded (aligned a mask) body
    aligned a mask slow = when (mask /= 0) $ do t <- fresh; ri R.AndImmediate t a mask; branch t slow
    intBinary = M.fromList [("$arc." ++ n, op) | (n, op) <- [("add", Add), ("sub", Sub), ("mul", Mul), ("div", Div)]]
    reads = M.fromList [("$arc.memread" ++ n, (op, mask, small)) | (n, op, mask, small) <- [("8", R.LoadByte, 0, True), ("16", R.LoadHalf, 1, True), ("32", R.Load32, 3, True), ("64", R.Load64, 7, False)]]
    writes = M.fromList [("$arc.memwrite" ++ n, (op, mask, small)) | (n, op, mask, small) <- [("8", R.StoreByte, 0, True), ("16", R.StoreHalf, 1, True), ("32", R.Store32, 3, True), ("64", R.Store64, 7, False)]]

rvScalarAdapter :: VReg -> Scalar.ScalarAdapter -> [VReg] -> S ()
rvScalarAdapter d adapter args' = case (adapter, args') of
  (Scalar.Binary op, [a, b]) -> rr (case op of Scalar.WordAdd -> R.Add; Scalar.WordSub -> R.Subtract; Scalar.WordAnd -> R.And; Scalar.WordOr -> R.Or; Scalar.WordXor -> R.Xor) d a b
  (Scalar.WordNot, [a]) -> ri R.XorImmediate d a (-1)
  (Scalar.WordFromInt, [a]) -> ri R.ShiftRightArithmeticImmediate d a 1
  (Scalar.WordToInt, [a]) -> rvTagged a d
  (Scalar.Compare op, [a, b]) -> do t <- fresh; rr (R.Compare op) t a b; rvBool d t
  (Scalar.AddressIdentity, [a]) -> emit (plain (O.RV R.Move) [anyV d] [anyV a])
  (Scalar.AddressNull, [_]) -> li d 0
  (Scalar.AddressAdd, [a, b]) -> do t <- fresh; ri R.ShiftRightArithmeticImmediate t b 1; rr R.Add d a t
  -- An I32 is 2n+1 with n sign-extended. Only add, subtract, negate
  -- and ofI64 can leave that form: rvWrap32 restores it
  -- from any word whose low 33 bits are right. Sign extension keeps
  -- the unsigned order too, so every comparison is one on the words.
  (Scalar.I32Binary Scalar.WordAdd, [a, b]) -> do t <- fresh; s <- fresh; ri R.XorImmediate t a 1; rr R.Add s t b; rvWrap32 d s
  (Scalar.I32Binary Scalar.WordSub, [a, b]) -> do t <- fresh; s <- fresh; rr R.Subtract t a b; ri R.OrImmediate s t 1; rvWrap32 d s
  (Scalar.I32Binary Scalar.WordXor, [a, b]) -> do t <- fresh; rr R.Xor t a b; ri R.OrImmediate d t 1
  (Scalar.I32Binary Scalar.WordAnd, [a, b]) -> rr R.And d a b
  (Scalar.I32Binary Scalar.WordOr, [a, b]) -> rr R.Or d a b
  (Scalar.I32Not, [a]) -> ri R.XorImmediate d a (-2)
  (Scalar.I32Negate, [a]) -> do two <- fresh; li two 2; t <- fresh; rr R.Subtract t two a; rvWrap32 d t
  (Scalar.I32FromI64, [a]) -> do t <- fresh; rvTagged a t; rvWrap32 d t
  (Scalar.I32ToI64, [a]) -> ri R.ShiftRightArithmeticImmediate d a 1
  (Scalar.I32ToI64U, [a]) -> do t <- fresh; n <- fresh; ri R.ShiftLeftImmediate t a 31; li n 32; rr R.ShiftRight d t n
  (Scalar.CompareUnsigned op, [a, b]) -> do
    t <- fresh
    let (x, y) = if op `elem` [Gt, Le] then (b, a) else (a, b)
    rr R.LessUnsigned t x y
    if op `elem` [Le, Ge] then do n <- fresh; ri R.XorImmediate n t 1; rvBool d n else rvBool d t
  _ -> lift (Left "compiler error: checked scalar adapter arity")

rvWrap32 :: VReg -> VReg -> S ()
rvWrap32 d a = do t <- fresh; ri R.ShiftLeftImmediate t a 31; ri R.ShiftRightArithmeticImmediate d t 31

rvTagged :: VReg -> VReg -> S ()
rvTagged a result = do t <- fresh; ri R.ShiftLeftImmediate t a 1; ri R.OrImmediate result t 1

rvBool :: VReg -> VReg -> S ()
rvBool d t = do sh <- fresh; ri R.ShiftLeftImmediate sh t 8; ri R.OrImmediate d sh 10
