{-# LANGUAGE LambdaCase #-}

-- Codegen.Target.A64.Render — AArch64 assembly rendering, frame reservation,
-- save/restore pairing, and unit-local slow-path wrappers.

module Codegen.Target.A64.Render
  ( HartAccess (..),
    A64Config (..),
    savePairs,
    pairAccess,
    fuelSaveSymbol,
    allocSaveWrapper,
    fuelSaveWrapper,
    stackGrowWrapper,
    gsym,
    local,
    phys,
    reserveFrame,
    renderItem,
    hartReadFor,
    ldst,
    movImm,
  )
where

import Codegen.Annotation (EntryPoint (..), entryLabel)
import qualified Codegen.Call as Call
import Codegen.Frame
import Codegen.IR (CmpOp (..), FloatOp (..))
import qualified Codegen.Opcode as O
import qualified Codegen.Opcode.A64 as A
import Codegen.Policy (Policy (..), bumpAllocates)
import Codegen.Selected
import Codegen.Target.Common
import Data.Bits (shiftR, (.&.))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Word (Word64)

-- how generated code reaches the hart block
data HartAccess
  = HartX28 -- hosted AArch64 under fpr build: `mov x9, x28`
  | HartTlvMachO -- Darwin TLV descriptor call: _tlv_get_addr preserves all but x0, x16, x17
  | HartTlsElf -- local-exec TLS: mrs tpidr_el0 and the :tprel: adds
  | HartGlobal -- a loaded QOS app on a host without a hart register (qa64single): the global hart cell, as deTlsQosAppA64's single form loads it
  deriving (Eq, Ord, Show)

data A64Config = A64Config
  { cfgFormat :: ObjectFormat,
    cfgHart :: HartAccess,
    cfgPolicy :: Policy,
    cfgExports :: S.Set String, -- functions that get a visibility directive
    cfgWeak :: Bool, -- a library unit: unqualified globals are .weak
    cfgSelfLoops :: Bool, -- M3: self tail calls as loops (FPR_TYPED_IR_SELF_LOOPS, on unless 0)
    cfgForwardParams :: Bool,
    cfgFramelessEntry :: Bool, -- step 1: entry checks before the frame (FPR_TYPED_IR_FRAMELESS_ENTRY)
    cfgTune :: Tune
  }

-- The saved registers grouped for paired accesses: two adjacent words
-- whose lower offset is a multiple of 8 within the signed scaled range of
-- stp/ldp ([-512, 504]) form a pair, written as (registers, lowest
-- offset); a register without a partner, or beyond that range, is a single
-- access (never x27 with x28: x28 is not in the budget).
savePairs :: Layout -> [FrameObj] -> [([String], Integer)]
savePairs ly = go
  where
    off o = fromIntegral (M.findWithDefault (error "A64: a saved register without an offset") (foRef o) (lyOffset ly)) :: Integer
    nameOf o = case foKind o of SavedRegister p -> p; _ -> error "A64: not a saved register"
    go (a : b : rest)
      | off b == off a - 8, pairable (off b), take 1 (nameOf a) == take 1 (nameOf b) = ([nameOf b, nameOf a], off b) : go rest
    go (a : rest) = ([nameOf a], off a) : go rest
    go [] = []
    pairable o = o >= -512 && o <= 504 && o `mod` 8 == 0

-- `stp rb, ra, [x29, #lo]` stores rb at lo and ra at lo+8; `ldp` the reverse
pairAccess :: String -> String -> [String] -> Integer -> [String]
pairAccess paired single regs lo = case regs of
  [b, a] -> [paired ++ " " ++ b ++ ", " ++ a ++ ", [x29, #" ++ show lo ++ "]"]
  [a] -> ldst single (if single == "ldr" then "ldur" else "stur") a "x29" lo
  _ -> error "A64: a save group that is not one or two registers"

-- The tick's slow path: a unit-local wrapper saves every caller-saved
-- register the allocator may use (x0..x15, d0..d7) on the actor's own
-- stack around fpr_fuel_exhausted, so a tick clobbers nothing allocatable
-- (Codegen.Protocol). The actor may resume on another hart: the stack
-- moves with it, and x9..x11 (the hart read and the counter) are the
-- tick's implicit definitions, never read after it.
fuelSaveSymbol :: ObjectFormat -> String
fuelSaveSymbol _ = Call.runtimeName Call.FuelSaveEntry

-- The inline bump's refill: a unit-local wrapper saving every allocatable
-- register (x0..x15, d0..d7) around fpr_alloc; the raw size arrives in x16
-- and the cell leaves in x17 (both the bump's declared scratch).
allocSaveWrapper :: ObjectFormat -> [String]
allocSaveWrapper fmt =
  ["    .text", "    .balign 4", Call.runtimeName Call.AllocSaveEntry ++ ":",
   "    stp x29, x30, [sp, #-208]!", "    mov x29, sp"]
  ++ ["    stp x" ++ show r ++ ", x" ++ show (r + 1) ++ ", [sp, #" ++ show (16 + 8 * r) ++ "]" | r <- [0, 2 .. 14 :: Int]]
  ++ ["    stp d" ++ show r ++ ", d" ++ show (r + 1) ++ ", [sp, #" ++ show (144 + 8 * r) ++ "]" | r <- [0, 2 .. 6 :: Int]]
  ++ ["    mov x0, x16", "    bl " ++ (case fmt of MachO -> "_"; ELF -> "") ++ Call.runtimeName Call.AllocEntry, "    mov x17, x0"]
  ++ ["    ldp d" ++ show r ++ ", d" ++ show (r + 1) ++ ", [sp, #" ++ show (144 + 8 * r) ++ "]" | r <- [0, 2 .. 6 :: Int]]
  ++ ["    ldp x" ++ show r ++ ", x" ++ show (r + 1) ++ ", [sp, #" ++ show (16 + 8 * r) ++ "]" | r <- [0, 2 .. 14 :: Int]]
  ++ ["    ldp x29, x30, [sp], #208", "    ret", ""]

fuelSaveWrapper :: ObjectFormat -> [String]
fuelSaveWrapper fmt =
  ["    .text", "    .balign 4", fuelSaveSymbol fmt ++ ":"]
  ++ ["    stp x29, x30, [sp, #-208]!", "    mov x29, sp"]
  ++ ["    stp x" ++ show r ++ ", x" ++ show (r + 1) ++ ", [sp, #" ++ show (16 + 8 * r) ++ "]" | r <- [0, 2 .. 14 :: Int]]
  ++ ["    stp d" ++ show r ++ ", d" ++ show (r + 1) ++ ", [sp, #" ++ show (144 + 8 * r) ++ "]" | r <- [0, 2 .. 6 :: Int]]
  ++ ["    bl " ++ (case fmt of MachO -> "_"; ELF -> "") ++ Call.runtimeName Call.FuelEntry]
  ++ ["    ldp d" ++ show r ++ ", d" ++ show (r + 1) ++ ", [sp, #" ++ show (144 + 8 * r) ++ "]" | r <- [0, 2 .. 6 :: Int]]
  ++ ["    ldp x" ++ show r ++ ", x" ++ show (r + 1) ++ ", [sp, #" ++ show (16 + 8 * r) ++ "]" | r <- [0, 2 .. 14 :: Int]]
  ++ ["    ldp x29, x30, [sp], #208", "    ret", ""]

-- unit-local, x29-framed: preserves the argument registers around
-- fpr_stack_grow, so the entry checks can run before the frame exists.
-- The wrapper keeps the OLD sp (the caller adopts the returned one after
-- reloading its own state, the reserveFrame discipline) and passes the new
-- segment through in x0; x16 is the wrapper's scratch for the result.
stackGrowWrapper :: ObjectFormat -> [String]
stackGrowWrapper fmt =
  ["    .text", "    .balign 4", (case fmt of MachO -> "_"; ELF -> "") ++ Call.runtimeName Call.GrowStackSaveEntry ++ ":"]
  ++ ["    stp x29, x30, [sp, #-48]!", "    mov x29, sp"]
  ++ ["    stp x" ++ show r ++ ", x" ++ show (r + 1) ++ ", [sp, #" ++ show (16 + 8 * r) ++ "]" | r <- [0, 2 .. 6 :: Int]]
  ++ ["    bl " ++ (case fmt of MachO -> "_"; ELF -> "") ++ Call.runtimeName Call.GrowStackEntry]
  ++ ["    mov x16, x0"]
  ++ ["    ldp x" ++ show r ++ ", x" ++ show (r + 1) ++ ", [sp, #" ++ show (16 + 8 * r) ++ "]" | r <- [0, 2 .. 6 :: Int]]
  ++ ["    ldp x29, x30, [sp], #48", "    mov x0, x16", "    ret", ""]

gsym :: A64Config -> String -> String
gsym cfg s = case cfgFormat cfg of
  MachO | take 2 s == ".L" -> drop 1 s
        | otherwise -> '_' : s
  ELF -> s

-- function-local labels, unique across the unit through the function's symbol
local :: A64Config -> String -> Label -> String
local cfg fname (Label l) = gsym cfg (".Ltir_" ++ mangleName fname ++ "_" ++ l)

phys :: Phys -> String
phys (Phys p) = p

-- No allocated value exists yet: only incoming words and the link must
-- survive reservation. x17 carries the original SP into the full prologue.
-- The TLV lookup uses its documented preservation ABI (all but x0/x16/x17),
-- and hartReadFor parks x0 and the link around that lookup itself.
reserveFrame :: A64Config -> String -> Integer -> Int -> [String]
reserveFrame cfg name bytes argc =
  ["mov x10, sp"] ++ movImm "x11" bytes
  ++ ["cmp x10, x11", "b.lo " ++ slow, "sub x10, x10, x11"]
  ++ hartReadFor cfg
  ++ ["ldr x11, [x9, #456]", "cbz x11, " ++ slow,
      "sub x10, x10, x11", "ldr x11, [x9, #464]", "cmp x10, x11", "b.lo " ++ fast,
      slow ++ ":", "sub sp, sp, #" ++ show stageBytes]
  ++ concat [mem "str" ("x" ++ show i) "sp" (8 * fromIntegral i) | i <- [0 .. min argc 8 - 1]]
  ++ mem "str" "x30" "sp" (8 * fromIntegral argc)
  ++ hartReadFor cfg
  ++ concat [mem "ldr" "x11" "x9" (8 * fromIntegral (i - 7)) ++ mem "str" "x11" "sp" (8 * fromIntegral i) | i <- [8 .. argc - 1]]
  ++ ["add x0, sp, #" ++ show stageBytes] ++ movImm "x1" bytes
  ++ ["bl " ++ gsym cfg (Call.runtimeName Call.ReserveStackEntry), "mov x10, x0"]
  ++ hartReadFor cfg
  ++ concat [mem "ldr" "x11" "sp" (8 * fromIntegral i) ++ mem "str" "x11" "x9" (8 * fromIntegral (i - 7)) | i <- [8 .. argc - 1]]
  ++ concat [mem "ldr" ("x" ++ show i) "sp" (8 * fromIntegral i) | i <- [0 .. min argc 8 - 1]]
  ++ mem "ldr" "x30" "sp" (8 * fromIntegral argc)
  ++ ["add x17, sp, #" ++ show stageBytes, "cbz x10, " ++ same, "mov sp, x10", "b " ++ ready,
      same ++ ":", "mov sp, x17", "b " ++ ready, fast ++ ":", "mov x17, sp", ready ++ ":"]
  where
    stageBytes = ((fromIntegral (argc + 1) * 8 + 15) `div` 16) * 16 :: Integer
    mem op = ldst op (if op == "ldr" then "ldur" else "stur")
    label s = local cfg name (Label ("reserve_" ++ s))
    slow = label "slow"; fast = label "fast"; same = label "same"; ready = label "ready"

renderItem :: A64Config -> Layout -> Bool -> String -> Bool -> [([String], Integer)] -> [String] -> BumpRefills -> Item -> [String]
renderItem cfg _ _ fname _ _ _ _ (ILabel l) = [local cfg fname l ++ ":"]
renderItem cfg ly large fname frameless pairs restores pools (I i) =
  map indent (renderInst env (siOpcode i) (siDefs i) (siUses i))
  where
    env = RenderEnv cfg ly large fname frameless pairs restores pools i
    indent l = if last l == ':' then l else "    " ++ l -- a pseudo's internal labels stand in column one

-- x9 reads the hart under the configured hosted/QOS access contract
hartReadFor :: A64Config -> [String]
hartReadFor cfg = case cfgHart cfg of
  HartX28 -> ["mov x9, x28"]
  HartGlobal -> case cfgFormat cfg of
    MachO -> ["adrp x9, " ++ gsym cfg "fpr_posix_hart" ++ "@PAGE", "ldr x9, [x9, " ++ gsym cfg "fpr_posix_hart" ++ "@PAGEOFF]"]
    ELF -> ["adrp x9, fpr_posix_hart", "ldr x9, [x9, #:lo12:fpr_posix_hart]"]
  HartTlvMachO ->
    [ "sub sp, sp, #16",
      "stp x0, x30, [sp]",
      "adrp x0, _fpr_posix_hart@TLVPPAGE",
      "ldr x0, [x0, _fpr_posix_hart@TLVPPAGEOFF]",
      "ldr x16, [x0]",
      "blr x16",
      "ldr x17, [x0]",
      "ldp x0, x30, [sp]",
      "add sp, sp, #16",
      "mov x9, x17"
    ]
  HartTlsElf ->
    [ "mrs x9, tpidr_el0",
      "add x9, x9, :tprel_hi12:fpr_posix_hart",
      "add x9, x9, :tprel_lo12_nc:fpr_posix_hart",
      "ldr x9, [x9]"
    ]

-- a word load/store at base+off: unscaled within +-256, scaled when
-- positive and a multiple of 8 within the 12-bit field, otherwise through
-- x16 (never an operand register)
ldst :: String -> String -> String -> String -> Integer -> [String]
ldst scaled unscaled r b off
  | off >= -256 && off <= 255 = [unscaled ++ " " ++ r ++ ", [" ++ b ++ ", #" ++ show off ++ "]"]
  | off >= 0 && off `mod` 8 == 0 && off <= 32760 = [scaled ++ " " ++ r ++ ", [" ++ b ++ ", #" ++ show off ++ "]"]
  | otherwise = movImm "x16" off ++ ["add x16, " ++ b ++ ", x16", scaled ++ " " ++ r ++ ", [x16]"]

movImm :: String -> Integer -> [String]
movImm d n
  | n >= -65535 && n <= 65535 = ["mov " ++ d ++ ", #" ++ show n]
  | otherwise =
      let w = fromIntegral n :: Word64
          hws = [(w `shiftR` s) .&. 0xffff | s <- [0, 16, 32, 48]]
       in case hws of
            (h0 : hrest) ->
              ("movz " ++ d ++ ", #" ++ show h0)
                : ["movk " ++ d ++ ", #" ++ show h ++ ", lsl #" ++ show s | (h, s) <- zip hrest [16 :: Int, 32, 48], h /= 0]
            [] -> []

-- Helpers

data RenderEnv = RenderEnv
  { reCfg :: A64Config,
    reLayout :: Layout,
    reLarge :: Bool,
    reFname :: String,
    reFrameless :: Bool,
    rePairs :: [([String], Integer)],
    reRestores :: [String],
    rePools :: BumpRefills,
    reInst :: SInstr
  }

renderInst :: RenderEnv -> O.Opcode -> [Operand] -> [Operand] -> [String]
renderInst env op ds us = case (op, ds, us) of
  (O.A64 A.Enter, [], []) -> if reFrameless env && not (null (rePairs env)) then [] else a64Enter env
  (O.A64 A.Save, [], []) -> case siAnnotation (reInst env) of
    SaveGroup k -> (if reFrameless env && k == 0 then a64Enter env else [])
      ++ (let (regs, lo) = rePairs env !! k in pairAccess "stp" "str" regs lo)
    _ -> error "A64 render: missing checked save-group annotation"
  (O.Common O.Params, _, []) -> [] -- the parameters are where the ABI put them
  (O.A64 A.FrameLoad, [d], [OF ref 0]) -> ldst "ldr" "ldur" (a64Reg d) "x29" (fromIntegral (a64Off env ref))
  (O.A64 A.FrameStore, [], [s, OF ref 0]) -> ldst "str" "stur" (a64Reg s) "x29" (fromIntegral (a64Off env ref))
  (O.A64 A.Move, [d], [s]) -> ["mov " ++ a64Reg d ++ ", " ++ a64Reg s]
  (O.A64 A.Literal, [d], [n]) -> movImm (a64Reg d) (a64Imm n)
  (O.A64 A.Address, [d], [OAddr s]) -> a64Address (reCfg env) (a64Reg d) (addressName s)
  (O.A64 A.ShiftLeftImmediate, [d], [s, n]) -> ["lsl " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #" ++ show (a64Imm n)]
  (O.A64 A.ShiftRightArithmeticImmediate, [d], [s, n]) -> ["asr " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #" ++ show (a64Imm n)]
  (O.A64 A.OrImmediate, [d], [s, n]) -> ["orr " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #" ++ show (a64Imm n)] -- 1: a valid bitmask immediate
  (O.A64 A.AndImmediate, [d], [s, n]) -> ["and " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #" ++ show (a64Imm n)]
  (O.A64 A.AddImmediate, [d], [s, n]) -> ["add " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #" ++ show (a64Imm n)]
  (O.A64 A.SubtractImmediate, [d], [s, n]) -> ["sub " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #" ++ show (a64Imm n)]
  (O.A64 A.XorImmediate, [d], [s, n]) -> ["eor " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #" ++ show (a64Imm n)]
  (O.A64 A.SignExtend63, [d], [s, _]) -> ["sbfx " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #0, #63"]
  (O.A64 A.SignExtend31, [d], [s, _]) -> ["sbfx " ++ a64Reg d ++ ", " ++ a64Reg s ++ ", #0, #31"]
  (O.A64 A.LoadByte, [d], [base, n]) -> ["ldrb w" ++ drop 1 (a64Reg d) ++ ", [" ++ a64Reg base ++ ", #" ++ show (a64Imm n) ++ "]"]
  (O.A64 A.LoadField, [d], [base, n]) -> ldst "ldr" "ldur" (a64Reg d) (a64Reg base) (a64Imm n)
  (O.A64 A.StoreField, [], [base, value, n]) -> ldst "str" "stur" (a64Reg value) (a64Reg base) (a64Imm n)
  (O.A64 A.StoreHeader, [], [base, value, n]) -> ["str w" ++ drop 1 (a64Reg value) ++ ", [" ++ a64Reg base ++ ", #" ++ show (a64Imm n) ++ "]"]
  (O.A64 A.LoadSigned32, [d], [s, n]) -> ["ldursw " ++ a64Reg d ++ ", [" ++ a64Reg s ++ ", #" ++ show (a64Imm n) ++ "]"]
  (O.A64 o, [d], [a, b]) | Just mnemonic <- a64BinaryMnemonic o -> [mnemonic ++ " " ++ a64Reg d ++ ", " ++ a64Reg a ++ ", " ++ a64Reg b]
  (O.A64 A.ShiftLeft, [d], [a, b]) -> ["lsl " ++ a64Reg d ++ ", " ++ a64Reg a ++ ", " ++ a64Reg b] -- the register-count form (lslv)
  (O.A64 A.ShiftRight, [d], [a, b]) -> ["lsr " ++ a64Reg d ++ ", " ++ a64Reg a ++ ", " ++ a64Reg b]
  (O.A64 A.CompareNegative, [], [a, b]) -> ["cmn " ++ a64Reg a ++ ", " ++ a64Reg b]
  (O.A64 A.Compare, [], [a, b]) -> ["cmp " ++ a64Reg a ++ ", " ++ a64Reg b]
  (O.A64 A.CompareImmediate, [], [a, n]) -> ["cmp " ++ a64Reg a ++ ", #" ++ show (a64Imm n)]
  (O.A64 (A.Set c), [d], []) -> ["cset " ++ a64Reg d ++ ", " ++ a64Condition c]
  (O.A64 (A.Select c), [d], [a, b]) -> ["csel " ++ a64Reg d ++ ", " ++ a64Reg a ++ ", " ++ a64Reg b ++ ", " ++ a64Condition c]
  (O.A64 (A.Branch c), [], [OL l]) -> ["b." ++ a64Condition c ++ " " ++ local (reCfg env) (reFname env) l]
  (O.A64 A.BranchZero, [], [r, OL l]) -> ["cbz " ++ a64Reg r ++ ", " ++ local (reCfg env) (reFname env) l]
  (O.A64 A.BranchNonzero, [], [r, OL l]) -> ["cbnz " ++ a64Reg r ++ ", " ++ local (reCfg env) (reFname env) l]
  (O.A64 A.Jump, [], [OL l]) -> ["b " ++ local (reCfg env) (reFname env) l]
  (O.Common O.JumpLoop, [], [OL l]) -> ["b " ++ local (reCfg env) (reFname env) l]
  (O.A64 A.Call, _, OCode s : _)
    | a64InlinePends (reCfg env), codeName s == halCallSymbol "$callPend" 1 -> a64PendPush (gsym (reCfg env) (codeName s))
    | a64InlinePends (reCfg env), codeName s == halCallSymbol "$callLeave" 2 -> a64PendPop (gsym (reCfg env) (codeName s))
    | otherwise -> ["bl " ++ gsym (reCfg env) (codeName s)]
  (O.A64 A.Push, [], [v]) -> ["sub sp, sp, #16", "str " ++ a64Reg v ++ ", [sp]"]
  (O.A64 A.ApplyN, [_], [OI n]) | n >= 1 && n <= 8 -> a64ApplyNFast (reCfg env) n
  (O.A64 A.ApplyN, [_], [OI n]) ->
    [ "mov x2, sp", "mov x1, #" ++ show n, "ldr x0, [sp, #" ++ show (16 * n) ++ "]",
      "bl " ++ gsym (reCfg env) (Call.runtimeName Call.ApplyEntry), "add sp, sp, #" ++ show (16 * (n + 1)) ]
  (O.A64 A.Panic, [], [OAddr s]) -> a64Address (reCfg env) "x0" (addressName s) ++ ["bl " ++ gsym (reCfg env) (Call.runtimeName Call.PanicEntry)]
  (O.A64 A.Ret, [], values) | not (null values) && length values <= 8 -> a64Epilogue env ++ ["ret"]
  (O.Common O.TailJump, [], OCode s : _)
    | a64InlinePends (reCfg env), codeName s == halCallSymbol "$callLeave" 2 ->
        -- the pop reads only the hart and the pending stack, so it can
        -- run before the epilogue; a region that opened still jumps
        let unwind = filter (/= "ret") (a64Epilogue env)
         in a64PendPopTest ++ ["mov x0, x1"] ++ unwind ++ ["ret", "3:"] ++ unwind ++ ["b " ++ gsym (reCfg env) (codeName s)]
    | otherwise -> a64Epilogue env ++ ["b " ++ gsym (reCfg env) (codeName s)]
  (O.Common O.StoreSpill, [], [s, OI j]) -> hartReadFor (reCfg env) ++ ldst "str" "stur" (a64Reg s) "x9" (8 * (1 + j))
  (O.Common O.LoadSpill, [d], [OI j]) -> case cfgHart (reCfg env) of
    HartX28 -> ldst "ldr" "ldur" (a64Reg d) "x28" (8 * (1 + j)) -- the hart register itself: no copy into x9
    _ -> hartReadFor (reCfg env) ++ ldst "ldr" "ldur" (a64Reg d) "x9" (8 * (1 + j))
  (O.A64 A.SubtractShifted1, [d], [a, b]) -> ["sub " ++ a64Reg d ++ ", " ++ a64Reg a ++ ", " ++ a64Reg b ++ ", asr #1"]
  (O.Common O.BumpAlloc, [d], [OI raw]) | Just c <- bumpCellFor (cfgPolicy (reCfg env)) raw -> a64Bump env (a64Reg d) c
  (O.Common O.EntryCheckTick, _, us') | reFrameless env -> a64FramelessChecks env (Just (tickWeightOf us'))
  (O.Common O.EntryCheck, _, _) | reFrameless env -> a64FramelessChecks env Nothing
  (O.Common O.EntryCheckTick, _, us') -> hartReadFor (reCfg env) ++ a64StackCheck env ++ a64TickN env (tickWeightOf us')
  (O.Common O.EntryCheck, _, _) -> hartReadFor (reCfg env) ++ a64StackCheck env
  (O.Common O.EntryTick, _, us') -> a64TickN env (tickWeightOf us')
  (O.Common O.TickN, _, us') -> a64TickN env (tickWeightOf us')
  (O.A64 A.PairLoad, [], [base, OI n]) -> ["ldr q" ++ show n ++ ", [" ++ a64Reg base ++ "]"]
  (O.A64 A.PairStore, [], [base, OI n]) -> ["str q" ++ show n ++ ", [" ++ a64Reg base ++ "]"]
  (O.A64 A.PairDuplicate, [], [src, OI n]) -> ["dup v" ++ show n ++ ".2d, " ++ a64Reg src]
  (O.A64 (A.PairBinary pop), [], [OI d, OI a, OI b]) ->
    [a64PairMnemonic pop ++ " v" ++ show d ++ ".2d, v" ++ show a ++ ".2d, v" ++ show b ++ ".2d"]
  (O.A64 (A.TreeCompare w c), [d], []) ->
    ["fcmp " ++ a64Freg w 16 ++ ", " ++ a64Freg w 17, "cset " ++ a64Reg d ++ ", " ++ a64FpCond c]
  (O.A64 A.FloatMove, [d], [src]) -> ["fmov " ++ a64Reg d ++ ", " ++ a64Reg src]
  (O.A64 (A.TreeLeaf bank w), [], [src, OI n]) ->
    ["fmov " ++ a64Freg w (16 + n) ++ ", " ++ a64FloatOperand bank w src]
  (O.A64 (A.TreeOutput bank w), [d], [OI n]) ->
    ["fmov " ++ a64FloatOperand bank w d ++ ", " ++ a64Freg w (16 + n)]
  (O.A64 (A.TreeNode w fop), [], [OI n]) ->
    ["f" ++ O.floatName fop ++ " " ++ a64Freg w (16 + n) ++ ", " ++ (if fop == FSqrt then "" else a64Freg w (16 + n) ++ ", ") ++ a64Freg w (17 + n)]
  (O.A64 A.IntToFloat, [d], [a]) -> ["scvtf d16, " ++ a64Reg a, "fmov " ++ a64Reg d ++ ", d16"]
  (O.A64 (A.FloatBinary O.FloatRegisters w fop), [d], [a, b]) ->
    ["f" ++ O.floatName fop ++ " " ++ a64FloatOperand O.FloatRegisters w d ++ ", " ++ (if fop == FSqrt then "" else a64FloatOperand O.FloatRegisters w a ++ ", ") ++ a64FloatOperand O.FloatRegisters w b]
  (O.A64 (A.FloatCompare O.FloatRegisters w c), [d], [a, b]) ->
    ["fcmp " ++ a64FloatOperand O.FloatRegisters w a ++ ", " ++ a64FloatOperand O.FloatRegisters w b, "cset " ++ a64Reg d ++ ", " ++ a64FpCond c]
  (O.A64 (A.FloatBinary O.WordBits w fop), [d], [a, b]) ->
    ["fmov " ++ a64Freg w 16 ++ ", " ++ a64FloatOperand O.WordBits w a,
     "fmov " ++ a64Freg w 17 ++ ", " ++ a64FloatOperand O.WordBits w b,
     "f" ++ O.floatName fop ++ " " ++ a64Freg w 16 ++ ", " ++ (if fop == FSqrt then "" else a64Freg w 16 ++ ", ") ++ a64Freg w 17,
     "fmov " ++ a64FloatOperand O.WordBits w d ++ ", " ++ a64Freg w 16]
  (O.A64 (A.FloatCompare O.WordBits w c), [d], [a, b]) ->
    ["fmov " ++ a64Freg w 16 ++ ", " ++ a64FloatOperand O.WordBits w a,
     "fmov " ++ a64Freg w 17 ++ ", " ++ a64FloatOperand O.WordBits w b,
     "fcmp " ++ a64Freg w 16 ++ ", " ++ a64Freg w 17, "cset " ++ a64Reg d ++ ", " ++ a64FpCond c]
  _ -> error ("A64 render: no form for " ++ show op ++ " " ++ show ds ++ " " ++ show us)

a64Reg :: Operand -> String
a64Reg = \case
  OP p -> phys p
  o -> error ("A64 render: an unplaced operand " ++ show o)

a64SReg :: Operand -> String
a64SReg o = "s" ++ drop 1 (a64Reg o)

a64WReg :: Operand -> String
a64WReg o = 'w' : drop 1 (a64Reg o)

a64Imm :: Operand -> Integer
a64Imm = \case
  OI n -> n
  o -> error ("A64 render: not an immediate " ++ show o)

a64Off :: RenderEnv -> FrameRef -> Int
a64Off env ref = M.findWithDefault (error "A64 render: an object without an offset") ref (lyOffset (reLayout env))

a64FpCond :: CmpOp -> String
a64FpCond c = case c of Lt -> "mi"; Le -> "ls"; Gt -> "gt"; Ge -> "ge"; Eq -> "eq"; Ne -> "ne"

a64Condition :: O.Condition -> String
a64Condition O.Overflow = "vs"
a64Condition O.NoOverflow = "vc"
a64Condition c = O.conditionName c

a64Freg :: O.Width -> Integer -> String
a64Freg O.Float64 n = "d" ++ show n
a64Freg O.Float32 n = "s" ++ show n

a64FloatOperand :: O.FloatBank -> O.Width -> Operand -> String
a64FloatOperand O.WordBits O.Float64 = a64Reg
a64FloatOperand O.WordBits O.Float32 = a64WReg
a64FloatOperand O.FloatRegisters O.Float64 = a64Reg
a64FloatOperand O.FloatRegisters O.Float32 = a64SReg

a64PairMnemonic :: O.SimdOp -> String
a64PairMnemonic pop = case pop of
  O.PairAdd -> "add"; O.PairSub -> "sub"; O.PairFloatAdd -> "fadd"; O.PairFloatSub -> "fsub"; O.PairFloatMul -> "fmul"

a64BinaryMnemonic :: A.Opcode -> Maybe String
a64BinaryMnemonic bop = case bop of
  A.Add -> Just "add"; A.Subtract -> Just "sub"; A.Multiply -> Just "mul"; A.Divide -> Just "sdiv"
  A.And -> Just "and"; A.Xor -> Just "eor"; A.Or -> Just "orr"; _ -> Nothing

-- a function value applied to exactly the arguments it still needs
-- is called directly when it holds at most two captured arguments
-- and its arity fits the registers (runtime.c fpr_applyN does the
-- same through callf): pap_t is tid/var, fn @8, arity @16, nargs @24,
-- captured args @32.  Captured args go first, then the pushed ones.
a64ApplyNFast :: A64Config -> Integer -> [String]
a64ApplyNFast cfg n =
  let held = [h | h <- [0, 1, 2], n + h <= 8]
      label h = show (5 + h)
      explicit h = ["ldr x" ++ show (h + i) ++ ", [sp, #" ++ show (16 * (n - 1 - i)) ++ "]" | i <- [0 .. n - 1]]
      captured h = ["ldr x" ++ show k ++ ", [x0, #" ++ show (32 + 8 * k) ++ "]" | k <- reverse [0 .. h - 1]]
      -- the code pointer first: the explicit args of an h = 0 call overwrite x0
      arm h = [label h ++ ":", "ldr x16, [x0, #8]"] ++ explicit h ++ captured h ++ ["blr x16", "b 2f"]
   in [ "ldr x0, [sp, #" ++ show (16 * n) ++ "]", "tst x0, #7", "b.ne 1f",
        "ldr w9, [x0]", "mov w10, #9001", "cmp w9, w10", "b.ne 1f",
        "ldp x9, x10, [x0, #16]", "sub x9, x9, x10", "cmp x9, #" ++ show n, "b.ne 1f" ]
      ++ concat [["cmp x10, #" ++ show h, "b.eq " ++ label h ++ "f"] | h <- held]
      ++ ["b 1f"]
      ++ concatMap arm held
      ++ [ "1:", "mov x2, sp", "mov x1, #" ++ show n,
           "bl " ++ gsym cfg (Call.runtimeName Call.ApplyEntry), "2:", "add sp, sp, #" ++ show (16 * (n + 1)) ]

-- Runtime frame contract: sp down, ra and the caller's fp at the top, fp = old sp
-- with FPR_TYPED_IR_LINK_PAIRS the link is one stp/ldp when its offset
-- is in the scaled signed range: the same two words, the same layout
a64LinkPaired :: RenderEnv -> Bool
a64LinkPaired env = tuneLinkPairs (cfgTune (reCfg env)) && lyBytes (reLayout env) - 16 <= 504

a64Enter :: RenderEnv -> [String]
a64Enter env =
  let n = fromIntegral (lyBytes (reLayout env)) :: Integer
   in if reLarge env then movImm "x16" n ++
        ["sub sp, sp, x16", "add x16, sp, x16", "stur x30, [x16, #-8]",
         "stur x29, [x16, #-16]", "mov x29, x16", "stur x17, [x29, #-24]"]
      else (if n < 4096 then ["sub sp, sp, #" ++ show n] else movImm "x16" n ++ ["sub sp, sp, x16"])
        ++ (if a64LinkPaired env then ["stp x29, x30, [sp, #" ++ show (n - 16) ++ "]"]
            else ldst "str" "stur" "x30" "sp" (n - 8) ++ ldst "str" "stur" "x29" "sp" (n - 16))
        ++ (if n < 4096 then ["add x29, sp, #" ++ show n] else ["add x29, sp, x16"])

-- the callee-saved registers come back first (x29-relative, so after a
-- stack-segment change they still read the frame they were saved in)
-- under the frameless entry, a block marked SkipRestores sits before
-- the first save group: no frame was built, the link is still in x30,
-- and sp was never moved, so the whole return is one instruction
a64Epilogue :: RenderEnv -> [String]
a64Epilogue env = if siAnnotation (reInst env) == SkipRestores && reFrameless env
  then ["ret"]
  else (if siAnnotation (reInst env) == SkipRestores then [] else reRestores env)
  ++ (if a64LinkPaired env then ["mov x9, x29", "ldp x29, x30, [x9, #-16]"]
      else ["ldur x30, [x29, #-8]", "mov x9, x29", "ldur x29, [x29, #-16]"])
  ++ ["ldur x9, [x9, #-24]" | reLarge env] ++ ["mov sp, x9"]

a64ParkArgs :: RenderEnv -> String -> String -> [String]
a64ParkArgs env scaled unscaled = concat
  [ldst scaled unscaled (a64Reg o) "x29" (fromIntegral (lyOffset (reLayout env) M.! FrameRef (entrySlot n)))
  | (n, o) <- zip [0 ..] (siDefs (reInst env))]

-- the frameless entry checks (step 1): the link is staged in the stack
-- headroom (FPR_STACK_HEADROOM, 64 KiB below stk_lo), both slow paths go
-- through unit-local register-preserving wrappers so the argument
-- registers survive without frame slots, and the growth branch reloads
-- the link from the OLD sp before adopting the new one, then restages
-- it there - reserveFrame's relocation discipline. The check budgets
-- the frame the first save group will build plus the staging word.
a64FramelessChecks :: RenderEnv -> Maybe Integer -> [String]
a64FramelessChecks env fuel =
  let cfg = reCfg env
      i = reInst env
      lbl = local cfg (reFname env)
      n = fromIntegral (lyBytes (reLayout env)) :: Integer
   in ["sub sp, sp, #16", "str x30, [sp]"]
  ++ hartReadFor cfg
  ++ [ "mov x10, sp",
       "sub x10, x10, #" ++ show (n + 16),
       "ldr x11, [x9, #" ++ show (8 * (1 + 56 :: Int)) ++ "]",
       "sub x10, x10, x11",
       "ldr x11, [x9, #" ++ show (8 * (2 + 56 :: Int)) ++ "]",
       "cmp x10, x11",
       "b.lo " ++ lbl (entryLabel i SameStack) ]
  ++ [ "bl " ++ gsym cfg (Call.runtimeName Call.GrowStackSaveEntry),
       "cbz x0, " ++ lbl (entryLabel i SameStack),
       "ldr x30, [sp], #16",
       "mov sp, x0",
       "sub sp, sp, #16",
       "str x30, [sp]" ]
  ++ [ lbl (entryLabel i SameStack) ++ ":" ]
  ++ hartReadFor cfg
  ++ (case fuel of
      Just w ->
        a64Charge w ++ [ "b.gt " ++ lbl (entryLabel i FuelReady),
          "bl " ++ fuelSaveSymbol (cfgFormat cfg),
          lbl (entryLabel i FuelReady) ++ ":" ]
      Nothing -> [])
  ++ [ "ldr x30, [sp], #16", lbl (entryLabel i StackReady) ++ ":" ]

a64StackCheck :: RenderEnv -> [String]
a64StackCheck env =
  let cfg = reCfg env
      i = reInst env
      lbl = local cfg (reFname env)
   in [ "mov x10, sp",
        "ldr x11, [x9, #" ++ show (8 * (1 + 56 :: Int)) ++ "]", -- stk_lo
        "sub x10, x10, x11",
        "ldr x11, [x9, #" ++ show (8 * (2 + 56 :: Int)) ++ "]", -- stk_span
        "cmp x10, x11",
        "b.lo " ++ lbl (entryLabel i StackReady)
      ] ++ a64ParkArgs env "str" "stur" ++ [
        "bl " ++ gsym cfg (Call.runtimeName Call.GrowStackEntry),
        "cbz x0, " ++ lbl (entryLabel i SameStack),
        "mov sp, x0",
        lbl (entryLabel i SameStack) ++ ":"
      ]
        ++ a64ParkArgs env "ldr" "ldur"
        ++ hartReadFor cfg -- the call clobbered x9
        ++ [lbl (entryLabel i StackReady) ++ ":"]

-- Call regions inline (runtime/fpr.h pend_stack): while the hart has the
-- running actor's pending stack and an open bump window, $callPend
-- pushes {0, the window's pool, its allocated gauge, no scope} and
-- $callLeave pops an entry whose region never opened.  Any other case
-- calls the runtime, which also sets the cell.  The call's argument and
-- result registers are its own; x9..x14 are free across a C call.
a64InlinePends :: A64Config -> Bool
a64InlinePends cfg = bumpAllocates (cfgPolicy cfg) && cfgHart cfg == HartX28

a64PendCell :: String
a64PendCell = "[x28, #" ++ show (8 * (1 + pendStackCell)) ++ "]"

a64PendPush :: String -> [String]
a64PendPush sym =
  [ "ldr x9, " ++ a64PendCell, "cbz x9, 3f",
    "ldr x10, [x28, #" ++ show (8 * (1 + bumpSlabCell)) ++ "]", "cbz x10, 3f",
    "ldp x11, x12, [x9, #8]", "cmp x11, x12", "b.hs 3f",
    "ldr x10, [x10, #" ++ show (8 * bumpSlabOwner) ++ "]",
    "ldr x12, [x10, #" ++ show (8 * bumpPoolAllocated) ++ "]",
    "ldr x13, [x9]", "add x13, x13, x11, lsl #" ++ show (3 + a64Log2 pendEntryWords),
    "stp xzr, x10, [x13]", "stp x12, xzr, [x13, #16]",
    "add x12, x11, #1", "str x12, [x9, #8]",
    "lsl x0, x11, #1", "orr x0, x0, #1", "b 4f",
    "3:", "bl " ++ sym, "4:" ]

a64PendPop :: String -> [String]
a64PendPop sym = a64PendPopTest ++ ["mov x0, x1", "b 4f", "3:", "bl " ++ sym, "4:"]

a64PendPopTest :: [String]
a64PendPopTest =
  [ "ldr x9, " ++ a64PendCell, "cbz x9, 3f",
    "ldr x11, [x9, #8]", "sub x11, x11, #1", "cmp x11, x0, asr #1", "b.ne 3f",
    "ldr x13, [x9]", "add x13, x13, x11, lsl #" ++ show (3 + a64Log2 pendEntryWords),
    "ldr x14, [x13, #24]", "cbnz x14, 3f",
    "str x11, [x9, #8]" ]

a64Log2 :: Integer -> Integer
a64Log2 n = if n <= 1 then 0 else 1 + a64Log2 (n `div` 2)

-- The inline bump (Protocol BumpAllocate; runtime/fpr.h bump_slab): x16
-- is the window's slab, x17 a scratch word, d the new cell's end and then
-- the cell.  Every test precedes every store, so a refill sees the
-- allocator exactly as the fast path found it; the refill passes the raw
-- size in x16 and takes the cell in x17 from fpr_alloc_save_local, which
-- preserves x0..x15 and d0..d7.  x30 is in the frame (every hosted
-- function's entry ticks through the same kind of call).
a64Bump :: RenderEnv -> String -> BumpCell -> [String]
a64Bump env d c =
  let i = reInst env
      lbl = local (reCfg env) (reFname env)
      t = show (bcTotal c)
      cell k = 8 * (1 + toInteger k)
      w k = 8 * k
      refill = lbl (entryLabel i BumpRefill)
      done = lbl (entryLabel i BumpDone)
   in [ "ldr x16, [x28, #" ++ show (cell bumpSlabCell) ++ "]",
        "cbz x16, " ++ refill,
        "ldr " ++ d ++ ", [x16, #" ++ show (w bumpSlabHp) ++ "]",
        "add " ++ d ++ ", " ++ d ++ ", #" ++ t,
        "ldr x17, [x16, #" ++ show (w bumpSlabEnd) ++ "]",
        "cmp " ++ d ++ ", x17",
        "b.hi " ++ refill,
        "ldr x17, [x28, #" ++ show (cell bumpBucketsCell) ++ "]",
        "ldr x17, [x17, #" ++ show (8 * bcIndex c) ++ "]",
        "cbnz x17, " ++ refill,
        "str " ++ d ++ ", [x16, #" ++ show (w bumpSlabHp) ++ "]",
        "sub " ++ d ++ ", " ++ d ++ ", #" ++ show (bcTotal c - bcPrefix c) ]
      ++ (if bcPrefix c == 8 then ["str x16, [" ++ d ++ ", #-8]"]
          else ["mov x17, #" ++ t, "stp x17, x16, [" ++ d ++ ", #-16]"])
      ++ ["str xzr, [" ++ d ++ ", #" ++ show p ++ "]" | Just p <- [bcPad c]]
      ++ [ "ldr x16, [x16, #" ++ show (w bumpSlabOwner) ++ "]",
           "ldr x17, [x16, #" ++ show (w bumpPoolAllocated) ++ "]",
           "add x17, x17, #" ++ t,
           "str x17, [x16, #" ++ show (w bumpPoolAllocated) ++ "]",
           "ldr x17, [x28, #" ++ show (cell bumpRegionCell) ++ "]",
           "add x17, x17, #" ++ t,
           "str x17, [x28, #" ++ show (cell bumpRegionCell) ++ "]",
           "b " ++ done,
           refill ++ ":" ]
      ++ (case bumpRefill (rePools env) i of
            Just shared -> ["bl " ++ lbl shared]
            Nothing -> ["mov x16, #" ++ show (bcRaw c),
                        "bl " ++ Call.runtimeName Call.AllocSaveEntry,
                        "mov " ++ d ++ ", x17"])
      ++ [done ++ ":"]

-- the counter is x27 (runtime/fpr.h fpr_fuel_set): one flag-setting
-- subtract and a branch, no hart read and no memory.  A weight past
-- twelve bits takes a shifted subtract first; past twenty-four it is
-- capped (no function in the corpus comes near 16 M instructions
-- between two ticks).
a64Charge :: Integer -> [String]
a64Charge n
  | n <= 4095 = ["subs x27, x27, #" ++ show n]
  | otherwise = let m = min n 0xffffff in
      ["sub x27, x27, #" ++ show (m `div` 4096) ++ ", lsl #12", "subs x27, x27, #" ++ show (m `mod` 4096)]

a64TickN :: RenderEnv -> Integer -> [String]
a64TickN env n =
  let cfg = reCfg env
      i = reInst env
      lbl = local cfg (reFname env)
   in a64Charge n ++ [
        "b.gt " ++ lbl (entryLabel i FuelReady)
      ] ++ a64ParkArgs env "str" "stur" ++ [
        "bl " ++ fuelSaveSymbol (cfgFormat cfg)
      ] ++ a64ParkArgs env "ldr" "ldur" ++ [
        lbl (entryLabel i FuelReady) ++ ":"
      ]

a64Address :: A64Config -> String -> String -> [String]
a64Address cfg d s = case cfgFormat cfg of
  MachO -> let g = gsym cfg s in ["adrp " ++ d ++ ", " ++ g ++ "@PAGE", "add " ++ d ++ ", " ++ d ++ ", " ++ g ++ "@PAGEOFF"]
  ELF -> ["adrp " ++ d ++ ", " ++ s, "add " ++ d ++ ", " ++ d ++ ", :lo12:" ++ s]
