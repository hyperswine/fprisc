{-# LANGUAGE LambdaCase #-}
-- Codegen.IR: the typed low-level IR between Core and native instructions
-- (docs/2026-10-20-TYPED-NATIVE-IR-PLAN.md, milestone M1).
--
-- One representation.  A function is a control-flow graph of blocks; a
-- block takes parameters (the join and loop-carried values: there are no
-- phi nodes), holds straight-line instructions over virtual values in
-- SSA form, and ends in exactly one terminator.  Every value has a type
-- that says what representation it has, not only what it means: a tagged
-- runtime word, an unboxed Int, a raw machine integer, a predicate, an
-- address, a float.  Conversions between representations are explicit
-- instructions, never implicit in an operand.
--
-- What the IR does NOT decide: physical registers, frame slots, which
-- instruction a target uses for an operation, whether a conversion pair
-- folds away.  Those are selection, allocation and frame layout (M2, M3).
-- What it DOES fix: the order of effects and traps, where the safepoints
-- are, which calls happen and what they may clobber.
--
-- Codegen.Eval and the C primitives in runtime/runtime.c define checked
-- operation semantics. Native selection must preserve them: Int + - * /
-- trap when the result leaves the
-- 63-bit range, / also on a zero divisor, each in program order, each
-- with the primitive's own message.  The reference evaluator
-- (Codegen.Eval) is the executable statement of these semantics.
module Codegen.IR
  ( Name, VId (..), BId (..), Width (..), Ty (..), IRProfile (..), irVersion,
    ArithOp (..), CmpOp (..), BitOp (..), ShiftOp (..), FloatOp (..), FloatUnaryOp (..), SimdExpr (..), FloatTree (..), FloatStep (..), simdCaptures, simdRegisters, ftreeLeaves, ftreeMap, ftreeRegisters, ftreeSchedule, ftreeScheduleAt, ftreeScratch, rvvLaneBound, rvvAccBound, intBits, Callee (..), CalleeKind (..), isForeign, calleeConvention,
    productCallResults, Op (..), isSolJitOp, ViewPart (..), headerWord, Instr (..), Term (..), Block (..), Fn (..), Program,
    Effect (..), opEffect, opUses, termUses, termSuccs, entrySignature, blockDefs, blockCallees, mapOpUses, mapTermUses,
    intMin, intMax, intFits64, intBounds, intFitsWidth, widthBits, wrapInt, arithSymbol, cmpSymbol, bitName, shiftName, arityCeiling,
    EntryConvention (..), FuelEntry (..),
    CodeSymbol (..), AddressSymbol (..), addressName,
  ) where

import Data.Int (Int64)
import Data.Word (Word64)
import qualified Data.Map.Strict as M

type Name = String

-- a virtual value: defined once, by a block parameter or an instruction
newtype VId = VId Int deriving (Eq, Ord, Show)

newtype BId = BId Int deriving (Eq, Ord, Show)

data Width = W32 | W64 deriving (Eq, Ord, Show)

-- Explicit IR profile: NativeIR for AOT FP-RISC compilation, SolJitIR for
-- Sol VM pure numeric kernels compiled in memory. The verifier rejects any
-- profile mismatch.
data IRProfile = NativeIR | SolJitIR deriving (Eq, Ord, Show)

-- Bumped whenever the shared SSA IR or SolJitIR semantics change; included in
-- compiled kernel cache keys alongside profile and target.
irVersion :: Int
irVersion = 1

-- The representation of a value.  M1 produces TVal, TInt and TPred; the
-- others are declared so the vocabulary is fixed before the milestones
-- that need them (raw words for the builtin adapters and workers,
-- addresses for the indexed-memory forms, floats for the F64 paths).
data Ty
  = TVal -- a tagged runtime word: a tagged Int (2n+1) or an object pointer
  | TInt -- unboxed language Int in the policy word width (31 or 63 signed bits)
  | TRaw Width -- a raw machine integer, no language range
  | TPred -- a predicate, 0 or 1
  | TAddr -- an unmanaged address
  | TF64 -- an IEEE binary64 value
  | TProduct Int -- private result of n tagged words, never a first-class SSA operand
  deriving (Eq, Ord, Show)

data ArithOp = Add | Sub | Mul | Div deriving (Eq, Ord, Show, Enum, Bounded)

data CmpOp = Lt | Gt | Le | Ge | Eq | Ne deriving (Eq, Ord, Show, Enum, Bounded)

-- the bitwise operations of the base profile (runtime/bits.c band, bor,
-- bxor): on the untagged Ints, bit for bit; the result always fits
data BitOp = BAnd | BOr | BXor deriving (Eq, Ord, Show, Enum, Bounded)

-- F64 arithmetic on IEEE binary64 bits held in a TVal (the 64-bit V ABI's
-- float representation): IEEE semantics, no trap, no fused multiply-add
-- the parts of a flat vector view: element count (0 unless flat), column base, 1 for an Int column; and the count
-- for one column kind alone (0 for the other kind too), which is what a read whose element type is known tests
data ViewPart = ViewLength | ViewBase | ViewInteger | ViewIntLength | ViewFloatLength deriving (Eq, Ord, Show, Enum, Bounded)

-- FSqrt is the square root of its operand, given twice (`OFloatBin FSqrt x x`): one
-- instruction on every target, correctly rounded as the C entry's is; never a tree node
data FloatOp = FAdd | FSub | FMul | FDiv | FSqrt deriving (Eq, Ord, Show, Enum, Bounded)

-- Unary IEEE binary64 operations for SolJitIR (sqrt, floor, round-to-nearest-even).
data FloatUnaryOp = FUSqrt | FUFloor | FURint | FURound32 deriving (Eq, Ord, Show, Enum, Bounded)

-- A two-lane SIMD map body: the lane, indexed scalar captures, literals
-- (an Int or F64 bits), and operations applied to both lanes (NEON/SSE2).
data SimdExpr = SLane | SCapture Int | SConst Integer | SInt ArithOp SimdExpr SimdExpr | SFloat FloatOp SimdExpr SimdExpr
  deriving (Eq, Ord, Show)

simdCaptures :: SimdExpr -> [Int]
simdCaptures (SCapture n) = [n]
simdCaptures (SInt _ a b) = simdCaptures a ++ simdCaptures b
simdCaptures (SFloat _ a b) = simdCaptures a ++ simdCaptures b
simdCaptures _ = []

-- Monotonic expression temporaries, excluding the dedicated lane register.
simdRegisters :: SimdExpr -> Int
simdRegisters SLane = 0
simdRegisters (SCapture _) = 1
simdRegisters (SConst _) = 1
simdRegisters (SInt _ a b) = 1 + simdRegisters a + simdRegisters b
simdRegisters (SFloat _ a b) = 1 + simdRegisters a + simdRegisters b

-- A tree of F64 operations over the bits of its leaves, computed in the
-- target's scratch floating-point registers with one move in per leaf and
-- one move out: the fused form of a chain of single-use OFloatBin results
-- (Simplify.fuseFloatTrees). Evaluating a node computes its left subtree in
-- register n and its right in n+1, so a tree needs ftreeRegisters of the
-- ftreeScratch registers every target reserves (d16.., xmm8.., ft0..).
data FloatTree = FLeaf VId | FNode FloatOp FloatTree FloatTree
  deriving (Eq, Ord, Show)

ftreeScratch :: Int
ftreeScratch = 8

ftreeLeaves :: FloatTree -> [VId]
ftreeLeaves (FLeaf v) = [v]
ftreeLeaves (FNode _ x y) = ftreeLeaves x ++ ftreeLeaves y

ftreeMap :: (VId -> VId) -> FloatTree -> FloatTree
ftreeMap f (FLeaf v) = FLeaf (f v)
ftreeMap f (FNode o x y) = FNode o (ftreeMap f x) (ftreeMap f y)

ftreeRegisters :: FloatTree -> Int
ftreeRegisters (FLeaf _) = 1
ftreeRegisters (FNode _ x y) = max (ftreeRegisters x) (1 + ftreeRegisters y)

-- The evaluation of a tree as steps, each one selected instruction with at
-- most one integer operand (an allocator reloads a bounded number of
-- spilled operands per instruction): a leaf moved into scratch register n,
-- a node computed in register n from n and n+1, and the root moved out.
data FloatStep = FSLeaf VId Int | FSNode FloatOp Int deriving (Eq, Ord, Show)

ftreeSchedule :: FloatTree -> ([FloatStep], Int)
ftreeSchedule t = (ftreeScheduleAt 0 t, 0)

ftreeScheduleAt :: Int -> FloatTree -> [FloatStep]
ftreeScheduleAt n (FLeaf v) = [FSLeaf v n]
ftreeScheduleAt n (FNode o x y) = ftreeScheduleAt n x ++ ftreeScheduleAt (n + 1) y ++ [FSNode o n]

-- The RISC-V V sum strip (Kernel.rvvPrefix): at most 64 lanes a strip, each
-- lane within the lane bound, the accumulator within the acc bound, so no
-- prefix of the strip can leave the Int range: 64 * 2^(bits-14) = 2^(bits-8)
-- and the acc bound keeps 2^(bits-8) of headroom below the limits.
rvvLaneBound, rvvAccBound :: Width -> Integer
rvvLaneBound w = 2 ^ (intBits w - 14)
rvvAccBound w = 2 ^ (intBits w - 1) - 2 ^ (intBits w - 8)

intBits :: Width -> Int
intBits W32 = 31
intBits W64 = 63

-- The machine shift of two raw words, used inside the exact shift's inline
-- path (Codegen.Expression.exactShift), which keeps the count in 0..61 and the
-- shifted value in range: the 64-bit shift of the untagged value, logical to
-- the right, wrapped to the 63-bit Int. A count outside 0..63 is the C
-- entry (runtime/bits.c: exact, a negative count traps).
data ShiftOp = Shl | Shr deriving (Eq, Ord, Show, Enum, Bounded)

-- A logical entry kind and its representation signature. Local/imported and
-- generated entries share the FP-RISC word ABI; Foreign names an existing C
-- runtime adapter. Physical argument placement is owned by Codegen.Calling.
data CalleeKind
  = Local -- a function of this unit (`fpr_fn_<mangled>`)
  | Imported -- another unit's export, same shapes, extern symbol
  | Foreign String -- a saturated primitive of declared arity: a C entry (`fpr_prim_fn_<mangled>` for a core primitive, `fpr_g_<mangled>_call<n>` for a HAL/foreign declaration), tagged words in and out
  | Generated String -- a function of the generated-code ABI under an explicit symbol: a specialized vector kernel or typed callback clone emitted in this unit (`fpr_vspec_...`, `fpr_tkfn_...`), called with the generated-code calling convention (docs/2026-10-22-TYPED-IR-KERNELS.md)
  deriving (Eq, Ord, Show)

isForeign :: Callee -> Bool
isForeign = (==CWords) . calleeConvention

calleeConvention :: Callee -> EntryConvention
calleeConvention c = case calleeKind c of
  Local -> FprWords
  Imported -> FprWords
  Foreign _ -> CWords
  Generated _ -> FprWords

data Callee = Callee
  { calleeName :: Name,
    calleeKind :: CalleeKind,
    calleeParams :: [Ty],
    calleeResult :: Ty
  }
  deriving (Eq, Ord, Show)

data Op
  = OConstInt Integer -- :: TInt; the literal fits the Int range
  | ONullary Int Int -- :: TVal; the immortal object of a nullary constructor (typeid, variant)
  | OString String -- immortal byte-string object, same encoding as the source literal
  | OBoxedFloat Width Integer -- TVal: an immortal RV32 numeric leaf; IEEE width and unsigned bits (not an Int payload)
  | OBigInt Integer -- TVal: an immortal big integer (T_BIGINT), a literal outside the small Int range
  | OMake Int Int [VId] -- allocate an immutable constructor with tagged fields
  | OReuse Int Int VId [VId] -- overwrite the fields of a constructor the program owns uniquely (Reuse.reuseFresh proved it), answer it; every field is evaluated before the first store
  | OAddress VId -- TVal -> TAddr; internal lowering, after the object/representation guard
  | OVectorView ViewPart VId -- TVal -> TInt, TAddr, TInt: one part of a vector handle's flat view (Codegen.VectorRead). Total: any
                             -- value answers, a flat Int or float column with its length, base and kind, everything else with
                             -- length 0. A handle is linear and no operation on the same handle value moves or resizes its
                             -- column, so the answer is a function of the value: shared and moved out of loops like any pure
                             -- operation, and expanded into its tests and loads by the simplifier's last pass
  | OIndex VId VId -- TAddr, TInt -> TAddr; address + index * target word bytes
  | OIndexByte VId VId -- TAddr, TInt -> TAddr; address + index, for byte-addressed data (String bytes)
  | OLoad Ty VId Int -- word load at a byte offset: TInt, TVal or TAddr; mutable memory, never CSE
  | OLoadByte VId Int -- zero-extended byte -> TInt (column kind descriptor)
  | OStore Ty VId Int VId -- word store, same representation as OLoad; uniquely owned vector
  | OSetField Int VId VId -- overwrite a zero-based constructor field of a uniquely owned cell (Core.Typed.Trmc)
  | OField Int VId -- read a statically typed constructor field (zero-based)
  | OStrLen VId -- checked String byte length -> TInt
  | OCharAt VId VId -- checked String and TInt byte index -> TInt
  | OTag VId -- TInt -> TVal: box as 2n+1
  | OUntag VId -- TVal -> TInt: the value is an Int by typing; a representation change, not a check
  | OWordOfInt VId -- TInt -> TVal: the integer's own bits, for a constructor field stored raw (Compiler.DataLayout.SmallBits); no value, so
                   -- nothing but a field store or OIntOfWord may use it
  | OIntOfWord Integer Integer VId -- TVal -> TInt: the integer such a field holds, known to lie between the two (its construction checked it)
  | OBoolOf VId -- TPred -> TVal: fpr_true / fpr_false
  | OTruth VId -- TVal -> TPred: a Bool object's variant
  | ONot VId -- TPred -> TPred
  | OIsInt VId -- TVal -> TPred: the tag bit (a tagged Int, not an object)
  | OTagTest Int Int VId -- TVal -> TPred: typeid and variant match (a tagged Int never matches)
  | OVariantTest Int Int VId -- TVal -> TPred: same answer as OTagTest (an Int or another type is no match), but
  | OVariantOf Int VId -- TVal -> TInt: variant (>= 0) when the value is an object with this typeid, else -1
  -- the typeid and variant words are compared as one 64-bit header word. A nominal
  -- type is not trusted: received messages are typed by their use, not checked.
  | OSymbol String -- :: TVal; the address of an immortal object the unit links against: a core primitive's object (fpr_prim_obj_), a HAL contract (fpr_g_)
  | OFunValue Name -- :: TVal; a program function's static PAP (its arity, no arguments), owned by Codegen.NativeData
  | OApply VId [VId] -- TVal, TVal.. -> TVal: the generic application through the runtime (fpr_applyN): partial, over-saturated, or of a computed head; allocates PAPs in the runtime, calls anything
  | OKernelArith ArithOp VId VId -- checked TInt arithmetic with the vector-kernel overflow/zero diagnostics
  | OArith ArithOp VId VId -- TInt TInt -> TInt; traps in program order with the primitive's message
  | OArithVal ArithOp VId VId -- TVal TVal -> TVal: exact Int + - * / (fast tagged path, slow path promotes/computes T_BIGINT)
  | OSmallWord VId -- TInt -> TPred: a word read from an Int column is a small Int, not the reference to a large one a wide column holds (runtime/vec_layout.h)
  | OArithFits ArithOp VId VId -- TInt TInt -> TPred: the exact result of a op b on two small Ints is a small Int (Div: and b /= 0); the raw-Int loop copies (Codegen.RawInts) branch on it before OArithU, and Codegen.Interval discharges it from the operands' bounds
  | OArithU ArithOp VId VId -- TInt TInt -> TInt, proven not to trap: no overflow check (Add/Sub: a difference-bound proof, Codegen.Interval; Div by a literal other than 0 and -1, and the Mul/Sub of a remainder by it: Simplify.foldDivisors), no zero test
  | OBit BitOp VId VId -- TInt TInt -> TInt: and, or, xor of the untagged values
  | OSarImm VId Int -- TInt -> TInt: arithmetic shift right by 0..63, the floor of the quotient by 2^k
  | OShlImm VId Int -- TInt -> TInt: shift left by 1..62, an unchecked product by 2^k (OArithU Mul proved not to overflow)
  | OBitVal BitOp VId VId -- TVal TVal -> TVal: exact Int band/bor/bxor (fast tagged path; slow path is bits.c, including T_BIGINT)
  | OShift ShiftOp VId VId -- TInt TInt -> TInt: value, count; the machine shift inside Lower.exactShift
  | OCmp CmpOp VId VId -- TInt TInt -> TPred
  | OCmpVal CmpOp VId VId -- TVal TVal -> TPred: exact Int < > <= >= (fast tagged path, slow path compares T_BIGINT)
  | OEqVal Bool VId VId -- TVal TVal -> TPred: deep structural equality (True) or inequality (False)
  | OBits Integer -- TVal: a raw 64-bit word, signed form (an F64 literal's IEEE bits)
  | OFloatBin FloatOp VId VId -- TVal TVal -> TVal: F64 arithmetic on the bits; semantics shared with Codegen.Eval
  | OI64Arith ArithOp VId VId -- TVal TVal -> TVal: I64 +, -, * on the raw 64-bit words an I64 box holds, two's-complement wrapping (docs/2026-10-05-I64.md; W64 only, never Div)
  | OI64Bit BitOp VId VId -- TVal TVal -> TVal: I64.and/or/xor on the raw words
  | OI64Cmp CmpOp VId VId -- TVal TVal -> TPred: signed I64 comparison of the raw words
  | OFloatOfInt VId -- TInt -> TVal: the bits of the F64 nearest the Int (ties to even: C's conversion, runtime.c F64.ofInt)
  | OFloatCmp CmpOp VId VId -- TVal TVal -> TPred: F64 ordered comparison (false on a NaN), != is its negation (true on a NaN)
  | OFloatTree FloatTree -- TVal leaves -> TVal: a tree of F64 operations in the scratch floating-point registers, one move in per leaf, one out (Simplify.fuseFloatTrees)
  | OFloatCmpTree CmpOp FloatTree FloatTree -- TVal leaves -> TPred, scratch roots 0/1
  | OFloat32Tree FloatTree -- F32 operations, rounded at every node
  | OFloat32CmpTree CmpOp FloatTree FloatTree
  | OFloat32Bin FloatOp VId VId -- TVal TVal -> TVal: F32 arithmetic on the low 32 bits of the word (the runtime's F32 word), inline (F32.+ - * /)
  | OFloat32Cmp CmpOp VId VId -- TVal TVal -> TPred: F32 ordered comparison, as OFloatCmp
  | OSafepointN Int -- n fuel ticks before a bounded SIMD pair or callback-free compaction strip
  | OSimdPair Bool SimdExpr [VId] VId -- raw captures (TInt or F64 bits), TAddr: the two Int (True) or F64 (False) lanes at the address, mapped in place through the expression (NEON/SSE2, one 128-bit register). An Int pair answers a TPred: False when a lane leaves the 63-bit range, and then the two words are as they were
  | ORvvVlMax -- :: TInt; RISC-V V: the lanes one vector register holds at the word's element width (vsetvli x0)
  | ORvvLanes VId VId -- TAddr, TInt n -> TPred: RISC-V V: vl = n, the n Int lanes at the address loaded into the vector unit, true when every lane is within rvvLaneBound; the lanes stay loaded for ORvvSumLoaded, which follows with no other vector operation between
  | ORvvSumLoaded VId -- TInt acc -> TInt: acc plus the lanes ORvvLanes loaded (vredsum), unchecked: the builder proved the bound
  | OCall Callee [VId] -- calleeParams -> calleeResult; clobbers every caller-saved register; any effect
  | OCallProduct Callee [VId] -- private product call: first TVal, followed by n-1 ordered OResult definitions
  | OResult Int -- :: TVal; ordered result 1..n-1, immediately following OCallProduct
  | OSafepoint -- the fuel tick: a runtime call that may deschedule the actor
  | OStackCheck -- the entry headroom check: a runtime call that may move sp to a new segment
  | OHartCell Int -- :: TInt; the raw word of the hart block at W*(1+j), the spill cells' addressing: j = 58 is the
                  -- allocation clock a loop region's back edge reads (fpr.h region_bytes; docs/2026-10-25-REGIONS-LOOPS-CALLS.md)
  | ORegionRoom VId -- TVal mark (a tagged Int; each target untags it, A64 inside the subtract) -> TPred: has the hart's allocation clock (cell 58) moved LESS than a region's slab, 64 KiB,
                    -- past the mark, modulo the tagged Int range?  ((clock - mark) << 3) <u (65536 << 3): the loop region's
                    -- back edge, true on the hot path so the hot body is the branch's fall-through
  -- ---- SolJitIR profile operations (rejected under NativeIR) ----
  | OConstRaw64 Int64 -- :: TRaw W64; full signed 64-bit integer literal
  | OConstF64 Word64 -- :: TF64; IEEE binary64 literal by exact bit pattern
  | OSolArith ArithOp VId VId -- TRaw W64 -> TRaw W64 -> TRaw W64; checked 64-bit signed arith (floored Div, poisons fuel cell on overflow/zero)
  | OSolArithU ArithOp VId VId -- TRaw W64 -> TRaw W64 -> TRaw W64; proven-safe 64-bit signed arith (no overflow/zero check)
  | ORawCmp CmpOp VId VId -- TRaw W64 -> TRaw W64 -> TPred; signed 64-bit comparison
  | OF64Bin FloatOp VId VId -- TF64 -> TF64 -> TF64; IEEE binary64 + - * /
  | OF64Unary FloatUnaryOp VId -- TF64 -> TF64; sqrt / floor / rint (nearest-even)
  | OF64Cmp CmpOp VId VId -- TF64 -> TF64 -> TPred; ordered IEEE binary64 comparison (Ne is true on NaN)
  | OF64FromRaw64 VId -- TRaw W64 -> TF64; signed int64 to f64 (scvtf / cvtsi2sd)
  | ORaw64FromF64 VId -- TF64 -> TRaw W64; truncating f64 to signed int64 (fcvtzs / cvttsd2si)
  | ORaw64OfPred VId -- TPred -> TRaw W64; 0 or 1
  | OPredOfRaw64 VId -- TRaw W64 -> TPred; /= 0
  | OLoadIdx Ty VId VId -- TAddr, TRaw W64 -> Ty (TRaw W64 | TF64 | TAddr); mem[base + 8*idx]
  | OStoreIdx Ty VId VId VId -- TAddr, TRaw W64, Ty -> (); mem[base + 8*idx] = val
  | OSolFuelTick -- () -> (); *fuel -= 1
  | OSolTrap -- () -> (); poison *fuel with fuelTrap (first poison wins)
  deriving (Eq, Ord, Show)

isSolJitOp :: Op -> Bool
isSolJitOp = \case
  OConstRaw64 {} -> True
  OConstF64 {} -> True
  OSolArith {} -> True
  OSolArithU {} -> True
  ORawCmp {} -> True
  OF64Bin {} -> True
  OF64Unary {} -> True
  OF64Cmp {} -> True
  OF64FromRaw64 {} -> True
  ORaw64FromF64 {} -> True
  ORaw64OfPred {} -> True
  OPredOfRaw64 {} -> True
  OLoadIdx {} -> True
  OStoreIdx {} -> True
  OSolFuelTick -> True
  OSolTrap -> True
  _ -> False

-- Validate the complete result packet before either verification or selection.
-- No instruction (including a safepoint), missing field, or reordered field can
-- separate the results of one transfer. All values are defined even when unused.
productCallResults :: Callee -> Maybe (VId, Ty) -> [Instr] -> Either String ([VId], [Instr])
productCallResults c first rest = case (calleeResult c, first) of
  (TProduct n, Just (v, TVal)) | n >= 2 && n <= 8 -> do
    (vs, more) <- fields [1..n-1] rest
    pure (v:vs, more)
  _ -> Left "product call: invalid result signature or first definition"
  where
    fields [] xs = Right ([], xs)
    fields (i:is) (Instr (Just (v, TVal)) (OResult j):xs) | i == j = do
      (vs, more) <- fields is xs
      pure (v:vs, more)
    fields _ _ = Left "product call: missing, reordered, or interrupted result packet"

-- an instruction defines at most one value
data Instr = Instr (Maybe (VId, Ty)) Op deriving (Eq, Ord, Show)

data Term
  = TRet VId -- the function's result, TVal
  | TRetProduct [VId] -- private result words, in source field order
  | TBr BId [VId] -- a jump with block arguments; to the entry block it is a self tail call
  | TCondBr VId BId [VId] BId [VId] -- predicate, then-target, else-target
  | TTailCall Callee [VId] -- parallel argument assignment, frame teardown, transfer
  | TUnreachable String -- a dead arm (Core's CErr: exhaustiveness proved it unreachable); if ever reached, it traps with this text (fpr_panic, runtime/runtime.c)
  deriving (Eq, Ord, Show)

data Block = Block
  { bId :: BId,
    bParams :: [(VId, Ty)],
    bInstrs :: [Instr],
    bTerm :: Term
  }
  deriving (Eq, Ord, Show)

-- The entry block's parameters are the function's parameters, in order;
-- a jump to the entry block is the self tail call, and passes through the
-- entry's safepoint and stack check like any other activation.
data Fn = Fn
  { fnName :: Name,
    fnSourceParams :: [Name], -- the Core parameter names, for dumps and diagnostics
    fnResult :: Ty, -- what `ret` answers: TVal for an FP-RISC function, a worker's raw kind
    fnEntry :: BId,
    fnBlocks :: [Block]
  }
  deriving (Eq, Ord, Show)

type Program = M.Map Name Fn

-- What an operation may do besides compute its result.  Selection and
-- allocation read this; the evaluator records it as events.
data Effect
  = Pure
  | MayTrap -- ends the actor with a reason, in program order
  | RuntimeCall -- calls the runtime: clobbers caller-saved registers, may deschedule
  | AnyEffect -- an FP-RISC call: anything observable may happen
  | Reads -- mutable memory read; ordered against stores and calls
  | Writes -- writes memory of an object it owns uniquely: never moved, merged or dropped
  deriving (Eq, Ord, Show)

opEffect :: Op -> Effect
opEffect = \case
  OConstInt _ -> Pure
  ONullary _ _ -> Pure
  OString _ -> Pure
  OBoxedFloat _ _ -> Pure
  OBigInt _ -> Pure
  OMake _ _ _ -> RuntimeCall
  OReuse _ _ _ _ -> Writes
  OAddress _ -> Pure
  OVectorView _ _ -> Pure
  OIndex _ _ -> Pure
  OIndexByte _ _ -> Pure
  OLoad _ _ _ -> Reads
  OLoadByte _ _ -> Reads
  OStore _ _ _ _ -> Writes
  OSetField _ _ _ -> Writes
  OField _ _ -> Pure
  OStrLen _ -> MayTrap
  OCharAt _ _ -> MayTrap
  OTag _ -> Pure
  OUntag _ -> Pure
  OWordOfInt _ -> Pure
  OIntOfWord _ _ _ -> Pure
  OBoolOf _ -> Pure
  OTruth _ -> Pure
  ONot _ -> Pure
  OIsInt _ -> Pure
  OTagTest _ _ _ -> Pure
  OVariantTest _ _ _ -> Pure
  OVariantOf _ _ -> Pure
  OSymbol _ -> Pure
  OFunValue _ -> Pure
  OApply _ _ -> AnyEffect
  OKernelArith _ _ _ -> MayTrap
  OArith _ _ _ -> MayTrap
  OArithVal _ _ _ -> RuntimeCall -- slow path promotes to T_BIGINT in the runtime
  OArithU _ _ _ -> Pure -- proven: no zero divisor, no overflow
  OSmallWord _ -> Pure
  OArithFits _ _ _ -> Pure
  OBit _ _ _ -> Pure
  OSarImm _ _ -> Pure
  OShlImm _ _ -> Pure
  OBitVal _ _ _ -> RuntimeCall -- slow path may allocate a T_BIGINT
  OShift _ _ _ -> MayTrap
  OCmp _ _ _ -> Pure
  OCmpVal _ _ _ -> RuntimeCall -- slow path compares T_BIGINT in the runtime
  OEqVal _ _ _ -> RuntimeCall -- deep equality is the C primitive unless both are tagged Ints
  OBits _ -> Pure
  OFloatBin _ _ _ -> Pure
  OI64Arith _ _ _ -> Pure
  OI64Bit _ _ _ -> Pure
  OI64Cmp _ _ _ -> Pure
  OFloatCmp _ _ _ -> Pure
  OFloatOfInt _ -> Pure
  OFloatCmpTree _ _ _ -> Pure
  OFloat32CmpTree _ _ _ -> Pure
  OFloat32Tree _ -> Pure
  OFloatTree _ -> Pure
  OFloat32Bin _ _ _ -> Pure
  OFloat32Cmp _ _ _ -> Pure
  OCall _ _ -> AnyEffect
  OCallProduct _ _ -> AnyEffect
  OResult _ -> AnyEffect -- never merged, moved or dropped away from its call
  OSafepoint -> RuntimeCall
  OStackCheck -> RuntimeCall
  OSafepointN _ -> RuntimeCall
  OSimdPair _ _ _ _ -> Writes
  ORvvVlMax -> Pure
  ORvvLanes _ _ -> Reads
  ORvvSumLoaded _ -> Reads
  OHartCell _ -> Reads -- the hart is per hart: an actor that migrates reads another, never hoisted
  ORegionRoom _ -> Reads
  OConstRaw64 _ -> Pure
  OConstF64 _ -> Pure
  OSolArith _ _ _ -> MayTrap
  OSolArithU _ _ _ -> Pure
  ORawCmp _ _ _ -> Pure
  OF64Bin _ _ _ -> Pure
  OF64Unary _ _ -> Pure
  OF64Cmp _ _ _ -> Pure
  OF64FromRaw64 _ -> Pure
  ORaw64FromF64 _ -> Pure
  ORaw64OfPred _ -> Pure
  OPredOfRaw64 _ -> Pure
  OLoadIdx _ _ _ -> Reads
  OStoreIdx _ _ _ _ -> Writes
  OSolFuelTick -> Writes
  OSolTrap -> MayTrap

opUses :: Op -> [VId]
opUses = \case
  OConstInt _ -> []
  OHartCell _ -> []
  ORegionRoom m -> [m]
  ONullary _ _ -> []
  OString _ -> []
  OBoxedFloat _ _ -> []
  OBigInt _ -> []
  OMake _ _ fs -> fs
  OReuse _ _ r fs -> r : fs
  OAddress v -> [v]
  OVectorView _ v -> [v]
  OIndex a i -> [a,i]
  OIndexByte a i -> [a,i]
  OLoad _ a _ -> [a]
  OLoadByte a _ -> [a]
  OStore _ a _ v -> [a,v]
  OSetField _ a v -> [a, v]
  OField _ v -> [v]
  OStrLen v -> [v]
  OCharAt s n -> [s, n]
  OTag v -> [v]
  OUntag v -> [v]
  OWordOfInt v -> [v]
  OIntOfWord _ _ v -> [v]
  OBoolOf v -> [v]
  OTruth v -> [v]
  ONot v -> [v]
  OIsInt v -> [v]
  OTagTest _ _ v -> [v]
  OVariantTest _ _ v -> [v]
  OVariantOf _ v -> [v]
  OSymbol _ -> []
  OFunValue _ -> []
  OApply f as -> f : as
  OKernelArith _ a b -> [a,b]
  OArith _ a b -> [a, b]
  OArithVal _ a b -> [a, b]
  OArithU _ a b -> [a, b]
  OSmallWord v -> [v]
  OArithFits _ a b -> [a, b]
  OBit _ a b -> [a, b]
  OSarImm a _ -> [a]
  OShlImm a _ -> [a]
  OBitVal _ a b -> [a, b]
  OShift _ a b -> [a, b]
  OCmp _ a b -> [a, b]
  OCmpVal _ a b -> [a, b]
  OEqVal _ a b -> [a, b]
  OBits _ -> []
  OFloatBin _ a b -> [a, b]
  OI64Arith _ a b -> [a, b]
  OI64Bit _ a b -> [a, b]
  OI64Cmp _ a b -> [a, b]
  OFloatCmp _ a b -> [a, b]
  OFloatOfInt a -> [a]
  OFloatCmpTree _ a b -> ftreeLeaves a ++ ftreeLeaves b
  OFloat32CmpTree _ a b -> ftreeLeaves a ++ ftreeLeaves b
  OFloat32Tree t -> ftreeLeaves t
  OFloatTree t -> ftreeLeaves t
  OFloat32Bin _ a b -> [a, b]
  OFloat32Cmp _ a b -> [a, b]
  OCall _ as -> as
  OCallProduct _ as -> as
  OResult _ -> []
  OSafepoint -> []
  OStackCheck -> []
  OSafepointN _ -> []
  OSimdPair _ _ caps a -> a:caps
  ORvvVlMax -> []
  ORvvLanes a n -> [a, n]
  ORvvSumLoaded a -> [a]
  OConstRaw64 _ -> []
  OConstF64 _ -> []
  OSolArith _ a b -> [a, b]
  OSolArithU _ a b -> [a, b]
  ORawCmp _ a b -> [a, b]
  OF64Bin _ a b -> [a, b]
  OF64Unary _ a -> [a]
  OF64Cmp _ a b -> [a, b]
  OF64FromRaw64 a -> [a]
  ORaw64FromF64 a -> [a]
  ORaw64OfPred a -> [a]
  OPredOfRaw64 a -> [a]
  OLoadIdx _ base idx -> [base, idx]
  OStoreIdx _ base idx val -> [base, idx, val]
  OSolFuelTick -> []
  OSolTrap -> []

termUses :: Term -> [VId]
termUses = \case
  TRet v -> [v]
  TRetProduct vs -> vs
  TBr _ as -> as
  TCondBr c _ as _ bs -> c : as ++ bs
  TTailCall _ as -> as
  TUnreachable _ -> []

-- the same operation or terminator over renamed values (the simplification
-- passes substitute one value for another)
mapOpUses :: (VId -> VId) -> Op -> Op
mapOpUses f = \case
  OConstInt n -> OConstInt n
  OHartCell j -> OHartCell j
  ORegionRoom m -> ORegionRoom (f m)
  ONullary t v -> ONullary t v
  OString s -> OString s
  OBoxedFloat width bits -> OBoxedFloat width bits
  OBigInt n -> OBigInt n
  OMake t v fs -> OMake t v (map f fs)
  OReuse t v r fs -> OReuse t v (f r) (map f fs)
  OAddress v -> OAddress (f v)
  OVectorView part v -> OVectorView part (f v)
  OIndex a i -> OIndex (f a) (f i)
  OIndexByte a i -> OIndexByte (f a) (f i)
  OLoad t a n -> OLoad t (f a) n
  OLoadByte a n -> OLoadByte (f a) n
  OStore t a n v -> OStore t (f a) n (f v)
  OSetField n a v -> OSetField n (f a) (f v)
  OField n v -> OField n (f v)
  OStrLen v -> OStrLen (f v)
  OCharAt s n -> OCharAt (f s) (f n)
  OTag v -> OTag (f v)
  OUntag v -> OUntag (f v)
  OWordOfInt v -> OWordOfInt (f v)
  OIntOfWord lo hi v -> OIntOfWord lo hi (f v)
  OBoolOf v -> OBoolOf (f v)
  OTruth v -> OTruth (f v)
  ONot v -> ONot (f v)
  OIsInt v -> OIsInt (f v)
  OTagTest t c v -> OTagTest t c (f v)
  OVariantTest t c v -> OVariantTest t c (f v)
  OVariantOf t v -> OVariantOf t (f v)
  OSymbol s -> OSymbol s
  OFunValue n -> OFunValue n
  OApply h as -> OApply (f h) (map f as)
  OKernelArith o a b -> OKernelArith o (f a) (f b)
  OArith o a b -> OArith o (f a) (f b)
  OArithVal o a b -> OArithVal o (f a) (f b)
  OArithU o a b -> OArithU o (f a) (f b)
  OSmallWord v -> OSmallWord (f v)
  OArithFits o a b -> OArithFits o (f a) (f b)
  OBit o a b -> OBit o (f a) (f b)
  OSarImm a k -> OSarImm (f a) k
  OShlImm a k -> OShlImm (f a) k
  OBitVal o a b -> OBitVal o (f a) (f b)
  OShift o a b -> OShift o (f a) (f b)
  OCmp o a b -> OCmp o (f a) (f b)
  OCmpVal o a b -> OCmpVal o (f a) (f b)
  OEqVal e a b -> OEqVal e (f a) (f b)
  OBits n -> OBits n
  OFloatBin o a b -> OFloatBin o (f a) (f b)
  OI64Arith o a b -> OI64Arith o (f a) (f b)
  OI64Bit o a b -> OI64Bit o (f a) (f b)
  OI64Cmp o a b -> OI64Cmp o (f a) (f b)
  OFloatCmp o a b -> OFloatCmp o (f a) (f b)
  OFloatOfInt a -> OFloatOfInt (f a)
  OFloatCmpTree o a b -> OFloatCmpTree o (ftreeMap f a) (ftreeMap f b)
  OFloat32CmpTree o a b -> OFloat32CmpTree o (ftreeMap f a) (ftreeMap f b)
  OFloat32Tree t -> OFloat32Tree (ftreeMap f t)
  OFloatTree t -> OFloatTree (ftreeMap f t)
  OFloat32Bin o a b -> OFloat32Bin o (f a) (f b)
  OFloat32Cmp o a b -> OFloat32Cmp o (f a) (f b)
  OCall c as -> OCall c (map f as)
  OCallProduct c as -> OCallProduct c (map f as)
  OResult n -> OResult n
  OSafepoint -> OSafepoint
  OStackCheck -> OStackCheck
  OSafepointN n -> OSafepointN n
  OSimdPair i e caps a -> OSimdPair i e (map f caps) (f a)
  ORvvVlMax -> ORvvVlMax
  ORvvLanes a n -> ORvvLanes (f a) (f n)
  ORvvSumLoaded a -> ORvvSumLoaded (f a)
  OConstRaw64 n -> OConstRaw64 n
  OConstF64 w -> OConstF64 w
  OSolArith o a b -> OSolArith o (f a) (f b)
  OSolArithU o a b -> OSolArithU o (f a) (f b)
  ORawCmp o a b -> ORawCmp o (f a) (f b)
  OF64Bin o a b -> OF64Bin o (f a) (f b)
  OF64Unary o a -> OF64Unary o (f a)
  OF64Cmp o a b -> OF64Cmp o (f a) (f b)
  OF64FromRaw64 a -> OF64FromRaw64 (f a)
  ORaw64FromF64 a -> ORaw64FromF64 (f a)
  ORaw64OfPred a -> ORaw64OfPred (f a)
  OPredOfRaw64 a -> OPredOfRaw64 (f a)
  OLoadIdx t base idx -> OLoadIdx t (f base) (f idx)
  OStoreIdx t base idx val -> OStoreIdx t (f base) (f idx) (f val)
  OSolFuelTick -> OSolFuelTick
  OSolTrap -> OSolTrap

mapTermUses :: (VId -> VId) -> Term -> Term
mapTermUses f = \case
  TRet v -> TRet (f v)
  TRetProduct vs -> TRetProduct (map f vs)
  TBr b as -> TBr b (map f as)
  TCondBr c t as e bs -> TCondBr (f c) t (map f as) e (map f bs)
  TTailCall c as -> TTailCall c (map f as)
  TUnreachable m -> TUnreachable m

termSuccs :: Term -> [(BId, [VId])]
termSuccs = \case
  TRet _ -> []
  TRetProduct _ -> []
  TBr b as -> [(b, as)]
  TCondBr _ t as e bs -> [(t, as), (e, bs)]
  TTailCall _ _ -> []
  TUnreachable _ -> []

-- The argument and result types of a function with one entry block.
entrySignature :: Fn -> Maybe ([Ty], Ty)
entrySignature f = case [b | b <- fnBlocks f, bId b == fnEntry f] of
  [b] -> Just (map snd (bParams b), fnResult f)
  _ -> Nothing

blockCallees :: Block -> [Callee]
blockCallees b = [c | Instr _ op <- bInstrs b, c <- opCallee op] ++ (case bTerm b of TTailCall c _ -> [c]; _ -> [])
  where
    opCallee op = case op of
      OCall c _ -> [c]
      OCallProduct c _ -> [c]
      _ -> []

blockDefs :: Block -> [(VId, Ty)]
blockDefs b = bParams b ++ [d | Instr (Just d) _ <- bInstrs b]


-- An object's first word on a little-endian target: typeid at +0, variant at +4.
headerWord :: Int -> Int -> Integer
headerWord t c = toInteger c * 4294967296 + toInteger t

-- the generated-code convention's arity ceiling: eight register arguments
-- and the 56 per-hart spill cells (fpr.h FPR_ARGSPILL, Codegen.spillCells;
-- docs/2026-10-21-NATIVE-IR-CONTRACTS.md "Arguments 9-64").  A definition,
-- call or tail transfer beyond it has no convention and is refused.
arityCeiling :: Int
arityCeiling = 64

-- the Int range of the 64-bit targets (docs/2026-10-12-INT-OVERFLOW.md)
intMin, intMax :: Integer
intMin = negate (2 ^ (62 :: Int))
intMax = 2 ^ (62 :: Int) - 1

intFits64 :: Integer -> Bool
intFits64 n = n >= intMin && n <= intMax

arithSymbol :: ArithOp -> String
arithSymbol = \case Add -> "+"; Sub -> "-"; Mul -> "*"; Div -> "/"

cmpSymbol :: CmpOp -> String
cmpSymbol = \case Lt -> "<"; Gt -> ">"; Le -> "<="; Ge -> ">="; Eq -> "=="; Ne -> "!="

-- the primitives' source names (their HAL entries are fpr_g_<name>_call2)
bitName :: BitOp -> String
bitName = \case BAnd -> "band"; BOr -> "bor"; BXor -> "bxor"

shiftName :: ShiftOp -> String
shiftName = \case Shl -> "BITSHIFTL"; Shr -> "BITSHIFTR"

widthBits :: Width -> Int
widthBits W32 = 32
widthBits W64 = 64

intBounds :: Width -> (Integer, Integer)
intBounds width = let half = 2 ^ (widthBits width - 2) in (-half, half - 1)

intFitsWidth :: Width -> Integer -> Bool
intFitsWidth width n = let (lo,hi) = intBounds width in n >= lo && n <= hi

wrapInt :: Width -> Integer -> Integer
wrapInt width n = let modulus = 2 ^ (widthBits width - 1); m = n `mod` modulus
                  in if m > snd (intBounds width) then m - modulus else m

-- Calling convention & linker symbol types
data EntryConvention = FprWords | CWords deriving (Eq,Ord,Show)
data FuelEntry = TicksFuel | NoFuel deriving (Eq,Ord,Show)

newtype CodeSymbol = CodeSymbol {codeName :: String} deriving (Eq,Ord,Show)
data AddressSymbol = StaticObject String | CodeAddress CodeSymbol | ExternalAddress String
  deriving (Eq,Ord,Show)
addressName :: AddressSymbol -> String
addressName address=case address of StaticObject name->name;CodeAddress code->codeName code;ExternalAddress name->name
