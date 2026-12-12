{-# LANGUAGE LambdaCase #-}

-- Codegen.Target.X64.Render — x86-64 assembly rendering, TLS/TLV cell access,
-- frame reservation, float literals, and unit-local slow-path wrappers.

module Codegen.Target.X64.Render
  ( X64Hart (..),
    X64Config (..),
    x64Format,
    x64RegisterClasses,
    callerSaved,
    argRegs,
    floatPoolNumbers,
    saveFloats,
    restoreFloats,
    keepingCall,
    keepsLive,
    keepingLabel,
    keepingWrappers,
    floatLiteralLabel,
    floatLiterals,
    fuelSaveWrapper,
    allocSaveWrapper,
    stackGrowWrapper,
    gsym,
    local,
    reserveFrame,
    TlsCell (..),
    loadCellFor,
    storeCellFor,
    renderItem,
  )
where

import Codegen.Annotation (EntryPoint (..), entryLabel)
import qualified Codegen.Call as Call
import qualified Codegen.Calling as Calling
import Codegen.Frame
import Codegen.IR (CmpOp (..), FloatOp (..))
import qualified Codegen.Opcode as O
import Codegen.Policy (Policy (..))
import Codegen.Selected
import Codegen.Target.Common
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data X64Hart = HartTls | HartBorrow | HartTlvMachO deriving (Eq, Show)

-- Mach-O is the only object format that reads its cells through TLV
-- descriptors, so the hart form names the format as well.
x64Format :: X64Hart -> ObjectFormat
x64Format = \case HartTlvMachO -> MachO; _ -> ELF

data X64Config = X64Config
  { cfgPolicy :: Policy,
    cfgExports :: S.Set String,
    cfgWeak :: Bool,
    cfgSelfLoops :: Bool, -- M3: self tail calls as loops (FPR_TYPED_IR_SELF_LOOPS, on unless 0)
    cfgForwardParams :: Bool,
    cfgTune :: Tune,
    cfgHart :: X64Hart,
    -- C9 stage 1 (docs/perf/2026-11-17-REGALLOC-DESIGN.md): shrink-wrapped
    -- saves, the short epilogue and live-set saves around the deep
    -- equality's slow path. Hosted x86-64 only; FPR_NO_X64_RA=1 is off.
    cfgFrames :: Bool
  }

x64RegisterClasses :: M.Map String RegClass
x64RegisterClasses = M.fromList $
  [(p, GPR) | p <- ["rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rsp", "rbp"] ++ ["r" ++ show n | n <- [8 :: Int .. 15]]]
  ++ [("xmm" ++ show n, FPR) | n <- [0 :: Int .. 15]]

callerSaved, argRegs :: [Phys]
callerSaved = Calling.callerClobbers Calling.X86_64
argRegs = Calling.argumentRegisters Calling.X86_64

floatPoolNumbers :: [Int]
floatPoolNumbers = [0 .. 5] ++ [8 .. 13]

-- the wrappers' float saves: twelve 8-byte slots below the pushes (96
-- bytes, so the call alignment is unchanged)
saveFloats, restoreFloats :: [String]
saveFloats = "    subq $96, %rsp" : ["    movq %xmm" ++ show n ++ ", " ++ show (8 * k) ++ "(%rsp)" | (k, n) <- zip [0 :: Int ..] floatPoolNumbers]
restoreFloats = ["    movq " ++ show (8 * k) ++ "(%rsp), %xmm" ++ show n | (k, n) <- zip [0 :: Int ..] floatPoolNumbers] ++ ["    addq $96, %rsp"]

keepingCall :: SInstr -> Bool
keepingCall i = siOpcode i == O.X64 O.Call && case siCalls i of
  [c] -> callEffect c == PreservingRuntime
  _ -> False

keepsLive :: SInstr -> Bool
keepsLive i = case siAnnotation i of
  KeepsLive _ -> True
  _ -> False

keepingLabel :: String -> Label
keepingLabel sym = Label ("keep_" ++ sym)

-- one wrapper per C entry a function calls this way, after its code.
-- Entered with rsp 8 mod 16 (the call site keeps the C alignment): eight
-- pushes, the 96 bytes of float saves and one alignment word realign it.
keepingWrappers :: X64Hart -> String -> [Item] -> [String]
keepingWrappers hart name body = concat
  [ [local hart name (keepingLabel sym) ++ ":"]
    ++ ["    pushq %" ++ g | g <- saved] ++ saveFloats
    ++ ["    subq $8, %rsp", "    call " ++ gsym hart sym, "    addq $8, %rsp"]
    ++ restoreFloats ++ ["    popq %" ++ g | g <- reverse saved] ++ ["    ret"]
  | sym <- S.toList (S.fromList [codeName s | I i <- body, keepingCall i, not (keepsLive i), OCode s : _ <- [siUses i]]) ]
  where saved = ["rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11"]

-- a function's F64 constants sit after its code, one 8-byte word each
floatLiteralLabel :: Integer -> Label
floatLiteralLabel n = Label ("f64_" ++ show (n `mod` (2 ^ (64 :: Int))))

floatLiterals :: X64Hart -> String -> [Item] -> [String]
floatLiterals hart name body = case S.toList (S.fromList [n | I i <- body, siOpcode i == O.X64 O.FloatLiteral, [OI n] <- [siUses i], n /= 0]) of
  [] -> []
  ns -> "    .p2align 3" : concat [[local hart name (floatLiteralLabel n) ++ ":", "    .quad " ++ show (n `mod` (2 ^ (64 :: Int)))] | n <- ns]

-- The tick's slow path: a unit-local wrapper saves the caller-saved
-- registers (rax, rcx, rdx, rsi, rdi, r8..r11) on the actor's stack around
-- fpr_fuel_exhausted. Entered with rsp 8 mod 16 (the tick keeps the C call
-- alignment), nine pushes realign it for the call.
fuelSaveWrapper :: X64Hart -> [String]
fuelSaveWrapper hart =
  ["    .text", "    .balign 16", Call.runtimeName Call.FuelSaveEntry ++ ":"]
  ++ ["    pushq %" ++ r | r <- saved] ++ saveFloats
  ++ ["    call " ++ gsym hart (Call.runtimeName Call.FuelEntry)]
  ++ restoreFloats ++ ["    popq %" ++ r | r <- reverse saved]
  ++ ["    ret", ""]
  where saved = ["rax", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11"]

-- The inline bump's refill: a unit-local wrapper saving every allocatable
-- register around fpr_alloc. Entered with rsp 8 mod 16, as the tick's
-- wrapper is; eight pushes and one alignment word realign it for the call.
-- The raw size arrives in r11 and the cell returns in r11.
allocSaveWrapper :: X64Hart -> [String]
allocSaveWrapper hart =
  ["    .text", "    .balign 16", Call.runtimeName Call.AllocSaveEntry ++ ":"]
  ++ ["    pushq %" ++ r | r <- saved] ++ saveFloats
  ++ ["    subq $8, %rsp", "    movq %r11, %rdi", "    call " ++ gsym hart (Call.runtimeName Call.AllocEntry),
      "    movq %rax, %r11", "    addq $8, %rsp"]
  ++ restoreFloats ++ ["    popq %" ++ r | r <- reverse saved]
  ++ ["    ret", ""]
  where saved = ["rax", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10"]

-- C9 stage 1: fpr_stack_grow behind a unit-local wrapper that keeps every
-- allocatable caller-saved register but rax (the entry declares rax, r10
-- and r11 written), the xmm pool included, so values stay where the
-- allocator put them through the entry check (Protocol.keepingEntry).
-- Entered with rsp 8 mod 16, as the tick's wrapper is; six pushes, the 96
-- bytes of float saves and one alignment word realign it. The new segment
-- (or 0) returns in rax; the caller adopts it.
stackGrowWrapper :: X64Hart -> [String]
stackGrowWrapper hart =
  ["    .text", "    .balign 16", gsym hart (Call.runtimeName Call.GrowStackSaveEntry) ++ ":"]
  ++ ["    pushq %" ++ g | g <- saved] ++ saveFloats
  ++ ["    subq $8, %rsp", "    call " ++ gsym hart (Call.runtimeName Call.GrowStackEntry), "    addq $8, %rsp"]
  ++ restoreFloats ++ ["    popq %" ++ g | g <- reverse saved]
  ++ ["    ret", ""]
  where saved = ["rcx", "rdx", "rsi", "rdi", "r8", "r9"]

gsym :: X64Hart -> String -> String
gsym hart s = case x64Format hart of
  MachO | take 2 s == ".L" -> drop 1 s
        | otherwise -> '_' : s
  ELF -> s

local :: X64Hart -> String -> Label -> String
local hart fname (Label l) = gsym hart (".Ltir_" ++ mangleName fname ++ "_" ++ l)

-- The caller's return PC remains on the original stack. A new segment gets
-- a copy for the ordinary frame header, while the third header word restores
-- the original entry RSP on every return or tail transfer. Include that PC
-- word in the new-top reservation. The staging frame aligns RSP for C.
reserveFrame :: X64Hart -> String -> Integer -> Int -> [String]
reserveFrame hart name bytes argc =
  ["movabsq $" ++ show (bytes + 8) ++ ", %r11", "cmpq %r11, %rsp", "jb " ++ slow,
   "negq %r11", "addq %rsp, %r11"] ++ loadCellFor hart HartPointer "%r10"
  ++ ["cmpq $0, 456(%r10)", "je " ++ slow, "subq 456(%r10), %r11",
      "cmpq 464(%r10), %r11", "jb " ++ fast, slow ++ ":", "subq $" ++ show stageBytes ++ ", %rsp"]
  ++ ["movq %" ++ reg ++ ", " ++ slot i | (i, Phys reg) <- zip [0 ..] (take argc argRegs)]
  ++ concat [loadCellFor hart cell "%r10" ++ ["movq %r10, " ++ slot i] | (i, cell) <- named]
  ++ loadCellFor hart HartPointer "%r10"
  ++ concat [["movq " ++ show (8 * (i - 7)) ++ "(%r10), %r11", "movq %r11, " ++ slot i] | i <- [8 .. argc - 1]]
  ++ ["leaq " ++ show stageBytes ++ "(%rsp), %rdi", "movabsq $" ++ show (bytes + 8) ++ ", %rsi",
      "call " ++ gsym hart (Call.runtimeName Call.ReserveStackEntry)]
  ++ loadCellFor hart HartPointer "%r10"
  ++ concat [["movq " ++ slot i ++ ", %r11", "movq %r11, " ++ show (8 * (i - 7)) ++ "(%r10)"] | i <- [8 .. argc - 1]]
  ++ concat [["movq " ++ slot i ++ ", %r11"] ++ storeCellFor hart cell "%r11" | (i, cell) <- named]
  ++ ["movq " ++ slot i ++ ", %" ++ reg | (i, Phys reg) <- zip [0 ..] (take argc argRegs)]
  ++ ["leaq " ++ show stageBytes ++ "(%rsp), %r10", "testq %rax, %rax", "jz " ++ same,
      "movq (%r10), %r11", "movq %r11, -8(%rax)", "leaq -8(%rax), %rsp", "jmp " ++ ready,
      same ++ ":", "movq %r10, %rsp", "jmp " ++ ready, fast ++ ":", "movq %rsp, %r10", ready ++ ":"]
  where
    stageBytes = ((argc * 8 + 15) `div` 16) * 16 + 8
    slot i = show (i * 8) ++ "(%rsp)"
    named = take (max 0 (argc - 6)) [(6, ArgumentCell Calling.Argument7), (7, ArgumentCell Calling.Argument8)]
    label s = local hart name (Label ("reserve_" ++ s))
    slow = label "slow"; fast = label "fast"; same = label "same"; ready = label "ready"

-- The renderer receives roles, never strings to decode as protocol tags.
data TlsCell = HartPointer | ArgumentCell Calling.ArgumentCell

cellName :: TlsCell -> String
cellName HartPointer = "fpr_posix_hart"
cellName (ArgumentCell cell) = Calling.cellSymbol cell

cellOff :: TlsCell -> String
cellOff HartPointer = "0"
cellOff (ArgumentCell cell) = show (Calling.cellOffset cell)

-- QOS publishes the host TLS displacement, shared by all hart threads.
-- The borrow block is {hart, a6, a7}; never use the app's ELF TLS offsets.
loadCellFor :: X64Hart -> TlsCell -> String -> [String]
loadCellFor hart cell dst = case hart of
  HartTls -> ["movq %fs:" ++ cellName cell ++ "@tpoff, " ++ dst]
  HartBorrow -> ["movq fpr_g_tlsoff(%rip), " ++ dst,
                 "movq %fs:" ++ cellOff cell ++ "(" ++ dst ++ "), " ++ dst]
  HartTlvMachO -> tlvSave ++ tlvAddress (cellName cell)
    ++ ["movq (%rax), %rax", "movq %rax, (%rsp)"] ++ tlvRestore ++ ["movq (%rsp), " ++ dst, "leaq 32(%rsp), %rsp"]

storeCellFor :: X64Hart -> TlsCell -> String -> [String]
storeCellFor hart cell src = case hart of
  HartTls -> ["movq " ++ src ++ ", %fs:" ++ cellName cell ++ "@tpoff"]
  HartBorrow -> let scratch = if src == "%r10" then "%r11" else "%r10" in
    ["movq fpr_g_tlsoff(%rip), " ++ scratch,
     "movq " ++ src ++ ", %fs:" ++ cellOff cell ++ "(" ++ scratch ++ ")"]
  HartTlvMachO -> tlvSave ++ ["movq " ++ src ++ ", (%rsp)"] ++ tlvAddress (cellName cell)
    ++ ["movq (%rsp), %rdi", "movq %rdi, (%rax)"] ++ tlvRestore ++ ["leaq 32(%rsp), %rsp"]

-- Darwin x86-64 thread-local variables are reached through a descriptor:
-- `movq _v@TLVP(%rip), %rdi; call *(%rdi)` returns the variable's address
-- in %rax for the calling thread, and the thunk preserves every register
-- but %rax and the flags (the contract clang relies on). Cell accesses
-- occur only at arrival, around calls and in the entry sequence, never
-- inside a flags window. Each access keeps rax, rdi and rbx in a 32-byte
-- block below rsp (slot 0 carries the value), and aligns rsp for the call
-- through rbx, since the entry sequence and the reservation stage run at
-- different alignments. Generated code keeps nothing below rsp.
tlvSave, tlvRestore :: [String]
tlvSave = ["leaq -32(%rsp), %rsp", "movq %rax, 24(%rsp)", "movq %rdi, 16(%rsp)", "movq %rbx, 8(%rsp)"]
tlvRestore = ["movq 8(%rsp), %rbx", "movq 16(%rsp), %rdi", "movq 24(%rsp), %rax"]

tlvAddress :: String -> [String]
tlvAddress cell =
  ["movq %rsp, %rbx", "andq $-16, %rsp", "movq " ++ gsym HartTlvMachO cell ++ "@TLVP(%rip), %rdi",
   "call *(%rdi)", "movq %rbx, %rsp"]

renderItem :: X64Config -> Layout -> Bool -> String -> [String] -> [String] -> BumpRefills -> Item -> [String]
renderItem cfg _ _ fname _ _ _ (ILabel l) = [local (cfgHart cfg) fname l ++ ":"]
renderItem cfg ly large fname saveLines restores pools (I i) =
  map indent (renderInst env (siOpcode i) (siDefs i) (siUses i))
  where
    env = RenderEnv cfg ly large fname saveLines restores pools i
    indent l = if last l == ':' then l else "    " ++ l

-- Helpers

data RenderEnv = RenderEnv
  { reCfg :: X64Config,
    reLayout :: Layout,
    reLarge :: Bool,
    reFname :: String,
    reSaveLines :: [String],
    reRestores :: [String],
    rePools :: BumpRefills,
    reInst :: SInstr
  }

renderInst :: RenderEnv -> O.Opcode -> [Operand] -> [Operand] -> [String]
renderInst env op ds us = case (op, ds, us) of
  (O.Common O.BumpAlloc, [d], [OI raw]) | Just c <- bumpCellFor (cfgPolicy (reCfg env)) raw -> x64Bump env (x64Reg d) c
  (O.X64 O.Enter, [], []) ->
    if reLarge env then ["movq %rbp, %rax", "movabsq $" ++ show (lyBytes (reLayout env)) ++ ", %r11",
                         "subq %r11, %rsp", "leaq 8(%rsp,%r11), %rbp",
                         "movq %rax, -16(%rbp)", "movq %r10, -24(%rbp)"]
    else ["subq $" ++ show (lyBytes (reLayout env)) ++ ", %rsp",
          "movq %rbp, " ++ show (lyBytes (reLayout env) - 8) ++ "(%rsp)",
          "leaq " ++ show (lyBytes (reLayout env) + 8) ++ "(%rsp), %rbp"]
  (O.X64 O.Save, [], []) -> reSaveLines env
  (O.Common O.Params, _, []) -> [] -- the parameters are where the ABI put them
  (O.Common O.LoadCell, [d], [OC cell]) -> loadCellFor hart (ArgumentCell cell) (x64Reg d)
  -- movq loads and stores an xmm register as well as a word
  (O.X64 O.FrameLoad, [d], [OF ref 0]) -> ["movq " ++ x64Slot env ref ++ ", " ++ x64Reg d]
  (O.X64 O.FrameStore, [], [s, OF ref 0]) -> ["movq " ++ x64Reg s ++ ", " ++ x64Slot env ref]
  (O.Common O.StoreCell, [], [s, OC cell]) -> storeCellFor hart (ArgumentCell cell) (x64Reg s)
  -- the hart block in whichever scratch register the value is not in
  -- (a spilled value is reloaded into %r10, the allocator's first
  -- scratch: the merge, docs/2026-10-21-TYPED-IR-MERGE.md)
  (O.Common O.StoreSpill, [], [s, OI j]) -> let h = if x64Reg s == "%r10" then "%r11" else "%r10" in
    loadCellFor hart HartPointer h ++ ["movq " ++ x64Reg s ++ ", " ++ show (8 * (1 + j)) ++ "(" ++ h ++ ")"]
  (O.Common O.LoadSpill, [d], [OI j]) -> loadCellFor hart HartPointer (x64Reg d) ++ ["movq " ++ show (8 * (1 + j)) ++ "(" ++ x64Reg d ++ "), " ++ x64Reg d]
  (O.X64 O.Move, [d], [s]) -> ["movq " ++ x64Reg s ++ ", " ++ x64Reg d]
  (O.X64 O.FloatMove, [d], [s]) -> [x64Fmove s d]
  -- +0.0 by xorps (no flags touched), anything else from the literals
  (O.X64 O.FloatLiteral, [d], [OI 0]) -> ["xorps " ++ x64Reg d ++ ", " ++ x64Reg d]
  (O.X64 O.FloatLiteral, [d], [OI n]) -> ["movsd " ++ local hart (reFname env) (floatLiteralLabel n) ++ "(%rip), " ++ x64Reg d]
  -- the shortest move that makes the constant (none touches the flags:
  -- a fused compare may sit between its test and its branch): a 32-bit
  -- move zero-extends, a quad move sign-extends 32 bits, movabs the rest
  (O.X64 O.Literal, [d], [OI n])
    | n >= 0, n < 2 ^ (32 :: Int) -> ["movl $" ++ show n ++ ", " ++ x64Word32 d]
    | n >= -(2 ^ (31 :: Int)), n < 0 -> ["movq $" ++ show n ++ ", " ++ x64Reg d]
    | otherwise -> ["movabsq $" ++ show n ++ ", " ++ x64Reg d]
  (O.X64 O.Address, [d], [OAddr s]) -> ["leaq " ++ gsym hart (addressName s) ++ "(%rip), " ++ x64Reg d]
  -- three-address forms through the address unit: no tie to a source's
  -- register and the flags untouched
  (O.X64 O.AddImmediate, [d], [s, n]) -> ["leaq " ++ x64Imm n ++ "(" ++ x64Reg s ++ "), " ++ x64Reg d]
  (O.X64 O.TagWord, [d], [s]) -> ["leaq 1(" ++ x64Reg s ++ "," ++ x64Reg s ++ "), " ++ x64Reg d]
  (O.X64 O.LoadByteIndexed, [d], [base, index, n]) -> ["movzbq " ++ x64Imm n ++ "(" ++ x64Reg base ++ "," ++ x64Reg index ++ "), " ++ x64Reg d]
  (O.X64 O.LoadByte, [d], [base, n]) -> ["movzbq " ++ x64Imm n ++ "(" ++ x64Reg base ++ "), " ++ x64Reg d]
  (O.X64 O.LoadField, [d], [base, n]) -> ["movq " ++ x64Imm n ++ "(" ++ x64Reg base ++ "), " ++ x64Reg d]
  (O.X64 O.StoreField, [], [base, value, n]) -> ["movq " ++ x64Reg value ++ ", " ++ x64Imm n ++ "(" ++ x64Reg base ++ ")"]
  (O.X64 O.StoreHeader, [], [base, value, n]) -> ["movl " ++ x64Word32 value ++ ", " ++ x64Imm n ++ "(" ++ x64Reg base ++ ")"]
  (O.X64 O.LoadSigned32, [d], [s, n]) -> ["movslq " ++ x64Imm n ++ "(" ++ x64Reg s ++ "), " ++ x64Reg d]
  (O.X64 O.SignExtend63, [d], [_, _]) -> ["shlq $1, " ++ x64Reg d, "sarq $1, " ++ x64Reg d]
  (O.X64 O.PairLoad, [], [base, OI n]) -> ["movdqu (" ++ x64Reg base ++ "), %xmm" ++ show n]
  (O.X64 O.PairStore, [], [base, OI n]) -> ["movdqu %xmm" ++ show n ++ ", (" ++ x64Reg base ++ ")"]
  (O.X64 O.PairDuplicate, [], [src, OI n]) -> ["movq " ++ x64Reg src ++ ", %xmm" ++ show n, "punpcklqdq %xmm" ++ show n ++ ", %xmm" ++ show n]
  (O.X64 (O.PairBinary pop), [], [OI d, OI a, OI b]) ->
    ["movdqa %xmm" ++ show a ++ ", %xmm" ++ show d, O.simdMnemonic pop ++ " %xmm" ++ show b ++ ", %xmm" ++ show d]
  -- Widths and operations retain their constructors through allocation.
  (O.X64 (O.TreeCompare w c), [d], []) ->
    let (x, y, pred') = x64Comparison c "%xmm8" "%xmm9"
     in ["cmp" ++ pred' ++ x64Suffix w ++ " " ++ y ++ ", " ++ x,
         x64MoveOut w x d, "andq $1, " ++ x64Reg d]
  (O.X64 (O.TreeLeaf O.WordBits w), [], [x, OI n]) -> [x64MoveIn w x ("%xmm" ++ show (8 + n))]
  (O.X64 (O.TreeOutput O.WordBits w), [d], [OI n]) -> [x64MoveOut w ("%xmm" ++ show (8 + n)) d]
  (O.X64 (O.TreeLeaf O.FloatRegisters _), [], [x, OI n]) -> ["movapd " ++ x64Reg x ++ ", %xmm" ++ show (8 + n)]
  (O.X64 (O.TreeOutput O.FloatRegisters _), [d], [OI n]) -> ["movapd %xmm" ++ show (8 + n) ++ ", " ++ x64Reg d]
  (O.X64 (O.TreeTest w c), [], []) ->
    [if c `elem` [Gt, Ge] then "ucomi" ++ x64Suffix w ++ " %xmm9, %xmm8" else "ucomi" ++ x64Suffix w ++ " %xmm8, %xmm9"]
  (O.X64 (O.TreeNode w fop), [], [OI n]) ->
    [O.floatName fop ++ x64Suffix w ++ " %xmm" ++ show (9 + n) ++ ", %xmm" ++ show (8 + n)]
  (O.X64 (O.IntToFloat O.WordBits), [d], [a]) -> ["cvtsi2sdq " ++ x64Reg a ++ ", %xmm14", "movq %xmm14, " ++ x64Reg d]
  -- cleared first: cvtsi2sd writes only the low lane and would wait on
  -- the register's previous value
  (O.X64 (O.IntToFloat O.FloatRegisters), [d], [a]) -> ["xorps " ++ x64Reg d ++ ", " ++ x64Reg d, "cvtsi2sdq " ++ x64Reg a ++ ", " ++ x64Reg d]
  -- two-address SSE: the result in d after a copy of a, or the operands
  -- swapped when d holds b and the operation commutes; sqrt reads b only
  (O.X64 (O.FloatBinary O.FloatRegisters w fop), [d], [a, b])
    | fop == FSqrt -> [O.floatName fop ++ x64Suffix w ++ " " ++ x64Reg b ++ ", " ++ x64Reg d]
    | x64Reg d == x64Reg a -> [O.floatName fop ++ x64Suffix w ++ " " ++ x64Reg b ++ ", " ++ x64Reg d]
    | x64Reg d /= x64Reg b -> [x64Fmove a d, O.floatName fop ++ x64Suffix w ++ " " ++ x64Reg b ++ ", " ++ x64Reg d]
    | fop `elem` [FAdd, FMul] -> [O.floatName fop ++ x64Suffix w ++ " " ++ x64Reg a ++ ", " ++ x64Reg d]
    | otherwise -> [x64Fmove a (OP (Phys "xmm15")), O.floatName fop ++ x64Suffix w ++ " " ++ x64Reg b ++ ", %xmm15", x64Fmove (OP (Phys "xmm15")) d]
  (O.X64 (O.FloatCompare O.FloatRegisters w c), [d], [a, b]) ->
    let (x, y, pred') = x64Comparison c a b
     in [x64Fmove x (OP (Phys "xmm15")),
         "cmp" ++ pred' ++ x64Suffix w ++ " " ++ x64Reg y ++ ", %xmm15",
         x64MoveOut w "%xmm15" d, "andq $1, " ++ x64Reg d]
  (O.X64 (O.FloatTest O.FloatRegisters w), [], [l, r']) -> ["ucomi" ++ x64Suffix w ++ " " ++ x64Reg r' ++ ", " ++ x64Reg l]
  (O.X64 (O.FloatTest O.WordBits w), [], [l, r']) ->
    [x64MoveIn w l "%xmm14", x64MoveIn w r' "%xmm15", "ucomi" ++ x64Suffix w ++ " %xmm15, %xmm14"]
  (O.X64 (O.FloatBinary O.WordBits w fop), [d], [a, b]) ->
    [x64MoveIn w a "%xmm14", x64MoveIn w b "%xmm15",
     O.floatName fop ++ x64Suffix w ++ " %xmm15, %xmm14", x64MoveOut w "%xmm14" d]
  -- Ordered predicates are false for NaN; inequality is true. gt/ge
  -- compare swapped operands, preserving the reference evaluator's rule.
  (O.X64 (O.FloatCompare O.WordBits w c), [d], [a, b]) ->
    let (x, y, pred') = x64Comparison c a b
     in [x64MoveIn w x "%xmm14", x64MoveIn w y "%xmm15",
         "cmp" ++ pred' ++ x64Suffix w ++ " %xmm15, %xmm14",
         x64MoveOut w "%xmm14" d, "andq $1, " ++ x64Reg d]
  (O.X64 o, [d], [_, n]) | Just mnemonic <- x64ImmediateMnemonic o ->
    [mnemonic ++ " $" ++ x64Imm n ++ ", " ++ x64Reg d]
  (O.X64 o, [d], [_, b]) | Just mnemonic <- x64BinaryMnemonic o ->
    [mnemonic ++ " " ++ x64Reg b ++ ", " ++ x64Reg d]
  (O.X64 O.ShiftLeft, [d], [_, c]) -> ["shlq " ++ x64Byte c ++ ", " ++ x64Reg d]
  (O.X64 O.ShiftRight, [d], [_, c]) -> ["shrq " ++ x64Byte c ++ ", " ++ x64Reg d]
  (O.X64 O.Divide, [_], [_, b]) -> ["cqto", "idivq " ++ x64Reg b]
  (O.X64 O.Compare, [], [a, b]) -> ["cmpq " ++ x64Reg b ++ ", " ++ x64Reg a]
  (O.X64 O.CompareImmediate, [], [a, n]) -> ["cmpq $" ++ x64Imm n ++ ", " ++ x64Reg a]
  (O.X64 O.TestImmediate, [], [a, n]) -> ["testq $" ++ x64Imm n ++ ", " ++ x64Reg a]
  (O.X64 (O.Set c), [d], []) -> ["set" ++ x64Cc c ++ " " ++ x64Byte d, "movzbq " ++ x64Byte d ++ ", " ++ x64Reg d]
  (O.X64 (O.Select c), [d], [_, a]) -> ["cmov" ++ x64Cc c ++ " " ++ x64Reg a ++ ", " ++ x64Reg d]
  (O.X64 (O.Branch c), [], [OL l]) -> ["j" ++ x64Cc c ++ " " ++ local hart (reFname env) l]
  (O.X64 O.BranchZero, [], [v, OL l]) -> ["testq " ++ x64Reg v ++ ", " ++ x64Reg v, "jz " ++ local hart (reFname env) l]
  (O.X64 O.BranchNonzero, [], [v, OL l]) -> ["testq " ++ x64Reg v ++ ", " ++ x64Reg v, "jnz " ++ local hart (reFname env) l]
  (O.X64 O.Jump, [], [OL l]) -> ["jmp " ++ local hart (reFname env) l]
  (O.Common O.JumpLoop, [], [OL l]) -> ["jmp " ++ local hart (reFname env) l]
  (O.X64 O.Call, _, OCode s : _) | keepingCall (reInst env), KeepsLive live <- siAnnotation (reInst env) -> x64KeepInline hart (codeName s) live
  (O.X64 O.Call, _, OCode s : _) | keepingCall (reInst env) -> ["subq $8, %rsp", "call " ++ local hart (reFname env) (keepingLabel (codeName s)), "addq $8, %rsp"]
  (O.X64 O.Call, _, OCode s : _) -> x64Call hart (codeName s)
  (O.X64 O.Push, [], [v]) -> ["subq $16, %rsp", "movq " ++ x64Reg v ++ ", (%rsp)"]
  (O.X64 O.ApplyN, [_], [OI n]) | n >= 1 && n <= 6 -> x64ApplyNFast hart n
  (O.X64 O.ApplyN, [_], [OI n]) -> ["movq %rsp, %rdx", "movq $" ++ show n ++ ", %rsi", "movq " ++ show (16 * n) ++ "(%rsp), %rdi"]
    ++ x64Call hart (Call.runtimeName Call.ApplyEntry) ++ ["addq $" ++ show (16 * (n + 1)) ++ ", %rsp"]
  (O.X64 O.Panic, [], [OAddr s]) -> ("leaq " ++ gsym hart (addressName s) ++ "(%rip), %rdi") : x64Call hart (Call.runtimeName Call.PanicEntry)
  (O.X64 O.Ret, [], values) | not (null values), length values <= 8 -> x64Epilogue env ++ ["ret"]
  (O.Common O.TailJump, [], OCode s : _) -> x64Epilogue env ++ ["jmp " ++ gsym hart (codeName s)]
  (O.Common O.EntryCheckTick, _, us') -> loadCellFor hart HartPointer "%r10" ++ x64StackCheck env ++ x64TickN env (tickWeightOf us')
  (O.Common O.EntryCheck, _, _) -> loadCellFor hart HartPointer "%r10" ++ x64StackCheck env
  (O.Common O.EntryTick, _, us') -> loadCellFor hart HartPointer "%r10" ++ x64TickN env (tickWeightOf us')
  (O.Common O.TickN, _, us') -> loadCellFor hart HartPointer "%r10" ++ x64TickN env (tickWeightOf us')
  _ -> error ("X64 render: no form for " ++ show (op, ds, us))
  where
    hart = cfgHart (reCfg env)

x64Reg :: Operand -> String
x64Reg = \case OP (Phys p) -> '%' : p; o -> error ("X64 render: unplaced operand " ++ show o)

x64Byte :: Operand -> String
x64Byte o = case x64Reg o of
  "%rax" -> "%al"; "%rcx" -> "%cl"; "%rdx" -> "%dl"; "%rsi" -> "%sil"; "%rdi" -> "%dil"; "%rbx" -> "%bl"
  p | p `elem` ["%r" ++ show n | n <- [8 :: Int .. 15]] -> p ++ "b"
  p -> error ("X64 render: no byte register for " ++ p)

x64Word32 :: Operand -> String
x64Word32 o = case x64Reg o of
  "%rax" -> "%eax"; "%rbx" -> "%ebx"; "%rcx" -> "%ecx"; "%rdx" -> "%edx"; "%rsi" -> "%esi"; "%rdi" -> "%edi"
  p -> p ++ "d"

x64Imm :: Operand -> String
x64Imm = \case OI n -> show n; o -> error ("X64 render: not an immediate " ++ show o)

x64Slot :: RenderEnv -> FrameRef -> String
x64Slot env ref = show (M.findWithDefault (error "X64 render: missing frame object") ref (lyOffset (reLayout env))) ++ "(%rbp)"

x64Cc :: O.Condition -> String
x64Cc = \case O.Equal -> "e"; O.NotEqual -> "ne"; O.Less -> "l"; O.Greater -> "g"; O.LessEqual -> "le"; O.GreaterEqual -> "ge"; O.Overflow -> "o"; O.NoOverflow -> "no"; O.UnsignedAboveEqual -> "ae"; O.UnsignedBelow -> "b"; O.UnsignedAbove -> "a"; O.UnsignedBelowEqual -> "be"

x64Call :: X64Hart -> String -> [String]
x64Call hart sym = ["subq $8, %rsp", "call " ++ gsym hart sym, "addq $8, %rsp"]

x64Suffix :: O.Width -> String
x64Suffix O.Float64 = "sd"
x64Suffix O.Float32 = "ss"

-- between two xmm registers the whole register; a word through movq
x64Fmove :: Operand -> Operand -> String
x64Fmove a d
  | x64IsXmm a && x64IsXmm d = "movapd " ++ x64Reg a ++ ", " ++ x64Reg d
  | otherwise = "movq " ++ x64Reg a ++ ", " ++ x64Reg d

x64IsXmm :: Operand -> Bool
x64IsXmm o = take 4 (x64Reg o) == "%xmm"

x64MoveIn :: O.Width -> Operand -> String -> String
x64MoveIn O.Float64 x dst = "movq " ++ x64Reg x ++ ", " ++ dst
x64MoveIn O.Float32 x dst = "movd " ++ x64Word32 x ++ ", " ++ dst

x64MoveOut :: O.Width -> String -> Operand -> String
x64MoveOut O.Float64 src d = "movq " ++ src ++ ", " ++ x64Reg d
x64MoveOut O.Float32 src d = "movd " ++ src ++ ", " ++ x64Word32 d

x64Comparison :: CmpOp -> a -> a -> (a, a, String)
x64Comparison c a b = case c of
  Lt -> (a, b, "lt"); Le -> (a, b, "le"); Gt -> (b, a, "lt"); Ge -> (b, a, "le"); Eq -> (a, b, "eq"); Ne -> (a, b, "neq")

x64ImmediateMnemonic :: O.X64Op -> Maybe String
x64ImmediateMnemonic iop = case iop of
  O.ShiftLeftImmediate -> Just "shlq"; O.ShiftRightArithmeticImmediate -> Just "sarq"
  O.OrImmediate -> Just "orq"; O.AndImmediate -> Just "andq"; O.XorImmediate -> Just "xorq"
  _ -> Nothing

x64BinaryMnemonic :: O.X64Op -> Maybe String
x64BinaryMnemonic bop = case bop of
  O.Add -> Just "addq"; O.Subtract -> Just "subq"; O.Multiply -> Just "imulq"
  O.And -> Just "andq"; O.Or -> Just "orq"; O.Xor -> Just "xorq"
  _ -> Nothing

-- a function value applied to exactly the arguments it still needs
-- is called directly when it holds at most two captured arguments
-- and its arity fits the six argument registers: the A64 fast path
-- (runtime.c fpr_applyN does the same through callf, which is what
-- every other case still reaches).  pap_t is tid/var, fn @8, arity
-- @16, nargs @24, captured args @32; captured args go first, then
-- the pushed ones.  The callee's entry tick charges its own fuel, as
-- it does when callf calls it; Bounds counts every line printed here.
x64ApplyNFast :: X64Hart -> Integer -> [String]
x64ApplyNFast hart n =
  let held = [h | h <- [0, 1, 2], n + h <= 6]
      label h = show (5 + h)
      argReg k = ["%rdi", "%rsi", "%rdx", "%rcx", "%r8", "%r9"] !! fromIntegral k
      explicit h = ["movq " ++ show (16 * (n - 1 - i')) ++ "(%rsp), " ++ argReg (h + i') | i' <- [0 .. n - 1]]
      captured h = ["movq " ++ show (32 + 8 * k) ++ "(%rax), " ++ argReg k | k <- [0 .. h - 1]]
      arm h = [label h ++ ":", "movq 8(%rax), %r11"] ++ explicit h ++ captured h
        ++ ["subq $8, %rsp", "call *%r11", "addq $8, %rsp", "jmp 2f"]
   in [ "movq " ++ show (16 * n) ++ "(%rsp), %rax", "testq $7, %rax", "jnz 1f",
        "cmpl $9001, (%rax)", "jne 1f",
        "movq 16(%rax), %r10", "subq 24(%rax), %r10", "cmpq $" ++ show n ++ ", %r10", "jne 1f",
        "movq 24(%rax), %r10" ]
      ++ concat [["cmpq $" ++ show h ++ ", %r10", "je " ++ label h ++ "f"] | h <- held]
      ++ ["jmp 1f"]
      ++ concatMap arm held
      ++ ["1:", "movq %rsp, %rdx", "movq $" ++ show n ++ ", %rsi", "movq " ++ show (16 * n) ++ "(%rsp), %rdi"]
      ++ x64Call hart (Call.runtimeName Call.ApplyEntry) ++ ["2:", "addq $" ++ show (16 * (n + 1)) ++ ", %rsp"]

-- the callee-saved registers come back first (rbp-relative, so after a
-- stack-segment change they still read the frame they were saved in)
-- a return the shrink-wrapped save point does not dominate restores
-- nothing (C9 stage 1); the short form pops the saved frame pointer
-- from where the prologue stored it (rbp - 16, below the return PC)
x64Epilogue :: RenderEnv -> [String]
x64Epilogue env = (if siAnnotation (reInst env) == SkipRestores then [] else reRestores env)
  ++ if cfgFrames (reCfg env) && not (reLarge env) then ["leaq -16(%rbp), %rsp", "popq %rbp"]
     else ["movq %rbp, %r11", "movq -16(%rbp), %rbp"]
          ++ [if reLarge env then "movq -24(%r11), %rsp" else "leaq -8(%r11), %rsp"]

-- the live-set form of a preserving call: the live caller-saved words
-- pushed, the live xmm values below them, one alignment word when the
-- count is even (the body runs at rsp 8 mod 16), then the C entry
x64KeepInline :: X64Hart -> String -> [Phys] -> [String]
x64KeepInline hart sym live =
  let gs = [p | Phys p <- live, M.lookup p x64RegisterClasses == Just GPR, Phys p `elem` callerSaved]
      fs = [p | Phys p <- live, M.lookup p x64RegisterClasses == Just FPR]
      pad = if even (length gs + length fs) then 8 else 0
      below = 8 * length fs + pad
   in ["pushq %" ++ g | g <- gs]
      ++ ["subq $" ++ show below ++ ", %rsp" | below > 0]
      ++ ["movq %" ++ f ++ ", " ++ show (8 * k) ++ "(%rsp)" | (k, f) <- zip [0 :: Int ..] fs]
      ++ ["call " ++ gsym hart sym]
      ++ ["movq " ++ show (8 * k) ++ "(%rsp), %" ++ f | (k, f) <- zip [0 :: Int ..] fs]
      ++ ["addq $" ++ show below ++ ", %rsp" | below > 0]
      ++ ["popq %" ++ g | g <- reverse gs]

x64ParkArgs :: RenderEnv -> Bool -> [String]
x64ParkArgs env save = ["movq " ++ (if save then x64Reg o ++ ", " ++ x64Slot env ref else x64Slot env ref ++ ", " ++ x64Reg o)
  | (n, o) <- zip [0 ..] (siDefs (reInst env)), let ref = FrameRef (entrySlot n)]

x64StackCheck :: RenderEnv -> [String]
x64StackCheck env =
  let hart = cfgHart (reCfg env)
      i = reInst env
      lbl = local hart (reFname env)
   in ["leaq 8(%rsp), %r11", "subq 456(%r10), %r11", "cmpq 464(%r10), %r11", "jb " ++ lbl (entryLabel i StackReady)]
      ++ x64ParkArgs env True ++ x64Call hart (Call.runtimeName (if Call.runtimeEvent Call.GrowStackSaveEntry `elem` siCalls i then Call.GrowStackSaveEntry else Call.GrowStackEntry))
      ++ ["testq %rax, %rax", "jz " ++ lbl (entryLabel i SameStack), "leaq -8(%rax), %rsp", lbl (entryLabel i SameStack) ++ ":"]
      ++ x64ParkArgs env False ++ loadCellFor hart HartPointer "%r10" ++ [lbl (entryLabel i StackReady) ++ ":"]

-- The inline bump (Protocol BumpAllocate; runtime/fpr.h bump_slab): r11
-- is the hart and then the pool, r10 the window's slab, d the new cell's
-- end and then the cell.  Every test precedes every store; the refill
-- passes the raw size in r11 and takes the cell in r11 from
-- fpr_alloc_save_local, which preserves every allocatable register.
--
-- A spilled (or dead) cell arrives here in an allocator scratch, and
-- x64's two scratches are r10 and r11 themselves: the fast path would
-- overwrite its own slab or hart with the cell.  It then builds the cell
-- in rax, borrowed around the fast path, and hands it to d once r10 and
-- r11 are done.  Nothing between the push and either pop touches rsp.
x64Bump :: RenderEnv -> String -> BumpCell -> [String]
x64Bump env dest c =
  let hart = cfgHart (reCfg env)
      i = reInst env
      lbl = local hart (reFname env)
      t = show (bcTotal c)
      cell k = show (8 * (1 + toInteger k))
      w k = show (8 * k)
      refill = lbl (entryLabel i BumpRefill)
      done = lbl (entryLabel i BumpDone)
      borrowed = dest `elem` ["%r10", "%r11"]
      d = if borrowed then "%rax" else dest
   in loadCellFor hart HartPointer "%r11"
      ++ ["pushq %rax" | borrowed]
      ++ [ "movq " ++ cell bumpSlabCell ++ "(%r11), %r10",
           "testq %r10, %r10",
           "jz " ++ refill,
           "movq " ++ cell bumpBucketsCell ++ "(%r11), " ++ d,
           "cmpq $0, " ++ show (8 * bcIndex c) ++ "(" ++ d ++ ")",
           "jne " ++ refill,
           "movq " ++ w bumpSlabHp ++ "(%r10), " ++ d,
           "addq $" ++ t ++ ", " ++ d,
           "cmpq " ++ w bumpSlabEnd ++ "(%r10), " ++ d,
           "ja " ++ refill,
           "movq " ++ d ++ ", " ++ w bumpSlabHp ++ "(%r10)",
           "addq $" ++ t ++ ", " ++ cell bumpRegionCell ++ "(%r11)",
           "movq " ++ w bumpSlabOwner ++ "(%r10), %r11",
           "addq $" ++ t ++ ", " ++ w bumpPoolAllocated ++ "(%r11)",
           "subq $" ++ show (bcTotal c - bcPrefix c) ++ ", " ++ d ]
      ++ ["movq $" ++ t ++ ", -16(" ++ d ++ ")" | bcPrefix c == 16]
      ++ ["movq %r10, -8(" ++ d ++ ")"]
      ++ ["movq $0, " ++ show p ++ "(" ++ d ++ ")" | Just p <- [bcPad c]]
      ++ concat [["movq %rax, " ++ dest, "popq %rax"] | borrowed]
      ++ [ "jmp " ++ done,
           refill ++ ":" ]
      ++ ["popq %rax" | borrowed]
      ++ (case bumpRefill (rePools env) i of
            Just shared -> ["call " ++ lbl shared]
            Nothing -> ["movq $" ++ show (bcRaw c) ++ ", %r11",
                        "subq $8, %rsp", "call " ++ Call.runtimeName Call.AllocSaveEntry, "addq $8, %rsp",
                        "movq %r11, " ++ dest])
      ++ [done ++ ":"]

-- the subtraction sets the flags the branch reads (jg after it: the
-- fuel was above the weight, so what is left is above zero)
x64TickN :: RenderEnv -> Integer -> [String]
x64TickN env n =
  let hart = cfgHart (reCfg env)
      i = reInst env
      lbl = local hart (reFname env)
   in ["subq $" ++ show (min n 0x7fffffff) ++ ", (%r10)", "jg " ++ lbl (entryLabel i FuelReady)]
      ++ x64ParkArgs env True ++ ["subq $8, %rsp", "call " ++ Call.runtimeName Call.FuelSaveEntry, "addq $8, %rsp"] ++ x64ParkArgs env False ++ [lbl (entryLabel i FuelReady) ++ ":"]
