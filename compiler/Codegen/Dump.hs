{-# LANGUAGE LambdaCase #-}
-- Codegen.Dump: a deterministic text form of a typed-IR function, for
-- diagnostics, fixtures and reviews.  Blocks print in the function's
-- order, values and blocks by their numbers; no map iteration order
-- leaks into the text.
module Codegen.Dump (dumpFn) where

import Codegen.IR
import Data.List (intercalate)

dumpFn :: Fn -> String
dumpFn fn =
  unlines $
    ("fn " ++ fnName fn ++ " (" ++ unwords (fnSourceParams fn) ++ ") -> " ++ ty (fnResult fn) ++ " entry " ++ block (fnEntry fn))
      : concatMap dumpBlock (fnBlocks fn)
  where
    dumpBlock b =
      (block (bId b) ++ "(" ++ intercalate ", " [value v ++ ": " ++ ty t | (v, t) <- bParams b] ++ "):")
        : map (("  " ++) . instr) (bInstrs b)
        ++ ["  " ++ term (bTerm b)]
    instr (Instr Nothing op) = opText op
    instr (Instr (Just (v, t)) op) = value v ++ ": " ++ ty t ++ " = " ++ opText op
    opText = \case
      OConstInt n -> "const " ++ show n
      OHartCell j -> "hart.cell " ++ show j
      ORegionRoom m -> "region.room " ++ value m
      ONullary t v -> "nullary " ++ show t ++ " " ++ show v
      OString s -> "string " ++ show s
      OBoxedFloat width bits -> "boxed-float" ++ show (widthBits width) ++ " " ++ show bits
      OBigInt n -> "bigint " ++ show n
      OMake t c fs -> "make " ++ show t ++ ":" ++ show c ++ args fs
      OReuse t c r fs -> "reuse " ++ value r ++ " as " ++ show t ++ ":" ++ show c ++ args fs
      OAddress v -> "address " ++ value v
      OVectorView part v -> "vector.view " ++ show part ++ " " ++ value v
      OIndex a i -> "index " ++ value a ++ " " ++ value i
      OIndexByte a i -> "indexbyte " ++ value a ++ " " ++ value i
      OLoad t a n -> "load " ++ show t ++ " " ++ value a ++ "+" ++ show n
      OLoadByte a n -> "load.byte " ++ value a ++ "+" ++ show n
      OStore t a n v -> "store " ++ show t ++ " " ++ value a ++ "+" ++ show n ++ " " ++ value v
      OSetField n a v -> "setfield " ++ show n ++ " " ++ value a ++ ", " ++ value v
      OField n v -> "field " ++ show n ++ " " ++ value v
      OStrLen v -> "strlen " ++ value v
      OCharAt s n -> "charAt " ++ value s ++ ", " ++ value n
      OTag v -> "tag " ++ value v
      OUntag v -> "untag " ++ value v
      OWordOfInt v -> "word " ++ value v
      OIntOfWord lo hi v -> "unword " ++ show lo ++ ".." ++ show hi ++ " " ++ value v
      OBoolOf v -> "boolof " ++ value v
      OTruth v -> "truth " ++ value v
      ONot v -> "not " ++ value v
      OIsInt v -> "isint " ++ value v
      OTagTest t c v -> "tagtest " ++ show t ++ " " ++ show c ++ " " ++ value v
      OVariantTest t c v -> "vartest " ++ show t ++ " " ++ show c ++ " " ++ value v
      OVariantOf t v -> "varof " ++ show t ++ " " ++ value v
      OSymbol sym -> "symbol " ++ sym
      OFunValue n -> "funvalue " ++ n
      OApply f as -> "apply " ++ value f ++ args as
      OKernelArith o a b -> "kernel." ++ show o ++ " " ++ value a ++ " " ++ value b
      OArith o a b -> "arith " ++ arithSymbol o ++ " " ++ value a ++ ", " ++ value b
      OArithVal o a b -> "arithval " ++ arithSymbol o ++ " " ++ value a ++ ", " ++ value b
      OArithU o a b -> "arith! " ++ arithSymbol o ++ " " ++ value a ++ ", " ++ value b
      OSmallWord v -> "small " ++ value v
      OArithFits o a b -> "fits " ++ arithSymbol o ++ " " ++ value a ++ ", " ++ value b
      OBit o a b -> "bit " ++ bitName o ++ " " ++ value a ++ ", " ++ value b
      OSarImm a k -> "sar " ++ value a ++ ", " ++ show k
      OShlImm a k -> "shl " ++ value a ++ ", " ++ show k
      OBitVal o a b -> "bitval " ++ bitName o ++ " " ++ value a ++ ", " ++ value b
      OShift o a b -> "shift " ++ shiftName o ++ " " ++ value a ++ ", " ++ value b
      OCmp o a b -> "cmp " ++ cmpSymbol o ++ " " ++ value a ++ ", " ++ value b
      OCmpVal o a b -> "cmpval " ++ cmpSymbol o ++ " " ++ value a ++ ", " ++ value b
      OEqVal eq a b -> (if eq then "eqval " else "neval ") ++ value a ++ ", " ++ value b
      OBits n -> "bits " ++ show n
      OFloatBin o a b -> "fbin " ++ (case o of FAdd -> "+"; FSub -> "-"; FMul -> "*"; FDiv -> "/"; FSqrt -> "sqrt") ++ " " ++ value a ++ ", " ++ value b
      OFloatOfInt a -> "f64.ofint " ++ value a
      OI64Arith o a b -> "i64 " ++ arithSymbol o ++ " " ++ value a ++ ", " ++ value b
      OI64Bit o a b -> "i64.bit " ++ bitName o ++ " " ++ value a ++ ", " ++ value b
      OI64Cmp o a b -> "i64.cmp " ++ cmpSymbol o ++ " " ++ value a ++ ", " ++ value b
      OFloatCmp o a b -> "fcmp " ++ cmpSymbol o ++ " " ++ value a ++ ", " ++ value b
      OFloatCmpTree o a b -> "fcmp-tree " ++ cmpSymbol o ++ " " ++ ftreeText a ++ ", " ++ ftreeText b
      OFloat32CmpTree o a b -> "fcmp32-tree " ++ cmpSymbol o ++ " " ++ ftreeText a ++ ", " ++ ftreeText b
      OFloat32Tree t -> "ftree32 " ++ ftreeText t
      OFloatTree t -> "ftree " ++ ftreeText t
      OFloat32Bin o a b -> "fbin32 " ++ (case o of FAdd -> "+"; FSub -> "-"; FMul -> "*"; FDiv -> "/"; FSqrt -> "sqrt") ++ " " ++ value a ++ ", " ++ value b
      OFloat32Cmp o a b -> "fcmp32 " ++ cmpSymbol o ++ " " ++ value a ++ ", " ++ value b
      OCall c as -> "call " ++ callee c ++ args as
      OCallProduct c as -> "callproduct " ++ callee c ++ args as
      OResult i -> "result " ++ show i
      OSafepoint -> "safepoint"
      OSafepointN n -> "safepoint x" ++ show n
      OSimdPair int e caps a -> "simd.pair " ++ (if int then "int " else "f64 ") ++ simdText e ++ " captures=[" ++ unwords (map value caps) ++ "] " ++ value a
      ORvvVlMax -> "rvv.vlmax"
      ORvvLanes a n -> "rvv.lanes " ++ value a ++ " " ++ value n
      ORvvSumLoaded acc -> "rvv.sum " ++ value acc
      OStackCheck -> "stackcheck"
      OConstRaw64 n -> "const.raw64 " ++ show n
      OConstF64 w -> "const.f64 0x" ++ show w
      OSolArith o a b -> "sol.arith " ++ arithSymbol o ++ " " ++ value a ++ ", " ++ value b
      OSolArithU o a b -> "sol.arith! " ++ arithSymbol o ++ " " ++ value a ++ ", " ++ value b
      ORawCmp o a b -> "raw.cmp " ++ cmpSymbol o ++ " " ++ value a ++ ", " ++ value b
      OF64Bin o a b -> "f64.bin " ++ (case o of FAdd -> "+"; FSub -> "-"; FMul -> "*"; FDiv -> "/"; FSqrt -> "sqrt") ++ " " ++ value a ++ ", " ++ value b
      OF64Unary o a -> "f64." ++ (case o of FUSqrt -> "sqrt"; FUFloor -> "floor"; FURint -> "rint"; FURound32 -> "round32") ++ " " ++ value a
      OF64Cmp o a b -> "f64.cmp " ++ cmpSymbol o ++ " " ++ value a ++ ", " ++ value b
      OF64FromRaw64 a -> "f64.from_raw64 " ++ value a
      ORaw64FromF64 a -> "raw64.from_f64 " ++ value a
      ORaw64OfPred a -> "raw64.of_pred " ++ value a
      OPredOfRaw64 a -> "pred.of_raw64 " ++ value a
      OLoadIdx t base idx -> "load.idx " ++ ty t ++ " " ++ value base ++ "[" ++ value idx ++ "]"
      OStoreIdx t base idx val -> "store.idx " ++ ty t ++ " " ++ value base ++ "[" ++ value idx ++ "] = " ++ value val
      OSolFuelTick -> "sol.fuel_tick"
      OSolTrap -> "sol.trap"
    term = \case
      TRet v -> "ret " ++ value v
      TRetProduct vs -> "retproduct " ++ unwords (map value vs)
      TBr b as -> "br " ++ block b ++ args as
      TCondBr c t as e bs -> "condbr " ++ value c ++ " -> " ++ block t ++ args as ++ " | " ++ block e ++ args bs
      TTailCall c as -> "tailcall " ++ callee c ++ args as
      TUnreachable msg -> "unreachable " ++ show msg
    callee c = calleeName c ++ (case calleeKind c of Imported -> "@import"; Foreign sym -> "@foreign:" ++ sym; Generated sym -> "@generated:" ++ sym; Local -> "")
      ++ " :: " ++ intercalate " " (map ty (calleeParams c)) ++ " -> " ++ ty (calleeResult c)
    args as = "(" ++ intercalate ", " (map value as) ++ ")"
    value (VId n) = "v" ++ show n
    block (BId n) = "b" ++ show n
    ty = \case
      TVal -> "val"
      TInt -> "int"
      TRaw W64 -> "raw64"
      TRaw W32 -> "raw32"
      TPred -> "pred"
      TAddr -> "addr"
      TF64 -> "f64"
      TProduct n -> "product" ++ show n

simdText :: SimdExpr -> String
simdText = \case
  SLane -> "lane"
  SCapture n -> "capture" ++ show n
  SConst n -> show n
  SInt o x y -> "(" ++ simdText x ++ " " ++ (case o of Add -> "+"; Sub -> "-"; Mul -> "*"; Div -> "/") ++ " " ++ simdText y ++ ")"
  SFloat o x y -> "(" ++ simdText x ++ " " ++ (case o of FAdd -> "f+"; FSub -> "f-"; FMul -> "f*"; FDiv -> "f/"; FSqrt -> "fsqrt") ++ " " ++ simdText y ++ ")"

ftreeText :: FloatTree -> String
ftreeText (FLeaf v) = "v" ++ show (let VId n = v in n)
ftreeText (FNode o x y) = "(" ++ ftreeText x ++ " " ++ (case o of FAdd -> "+"; FSub -> "-"; FMul -> "*"; FDiv -> "/"; FSqrt -> "sqrt") ++ " " ++ ftreeText y ++ ")"
