{-# LANGUAGE LambdaCase #-}
-- Native expression emission for checked plans and ownership Core.
--
-- The emitter accepts scalar arithmetic, control flow, immutable aggregates,
-- byte strings, generic apply, and runtime value-ABI calls (including floats).
-- Private workers retain their representation signatures and all entries
-- retain their declared stack/fuel obligations.  Everything else is refused
-- with a reason naming the form. The native-only driver rejects that
-- refusal; it never publishes partial IR or a translation fallback.
--
-- Evaluation order follows the runtime/evaluator contract: arguments left to right,
-- each fully evaluated before the next; a branch's arms are their own
-- blocks; a trap happens where its operation is.
module Codegen.Expression
  ( lowerFn, lowerProgram, Reason, Prim (..),
    -- shared with Codegen.LowerTyped (P2 typed lowering): the emission state,
    -- its helpers, the entry sequence and the global-name lowering
    L, Cx (..), lowerEntry, refuse, ended, fresh, freshB, newBlock, newBlock1,
    open, suspend, resume, emit, emitDo, close, coerce, asVal, asInt, asPred, unify,
    calleeOf, isPrimName, lowerGlobal, nullaryValue, arithOps, cmpOps, isStaticNominalTid,
    branchTail, branchValue, tailCall, nullaryTail, directTail, callValueWith, applyValue, integerValue, tagValue, exactArithmetic, compareValues,
    -- native expression emission
    Env, lowerVal, lowerTail, lowerPlanTail, VectorAccess, vectorAccess, lowerVector,
    -- products answered in registers
    bindValue, lowerBind, productWidth, productField, wholeFor, unpackProduct ) where

import Codegen.Builder
import Codegen.IR
import Codegen.LoopOptimize (formSelfLoop)
import Codegen.Placement (fuelTick, placeTicks)
import qualified Core.LoweringPlan as Plan
import Core.Primitives (entryTickName)
import Codegen.Policy
import qualified Codegen.VectorRead as ScalarVector
import qualified Codegen.StringRead as StringRead
import qualified Core.VectorRead as VectorRead
import Codegen.Target.Common (mangleName, functionSymbol)
import Control.Monad (when)
import Control.Monad.Except (throwError)
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M
import Compiler.DataLayout (Kind(..))
import Workers (ScalarSignatures)
import Core.Opt.PairReturns (productWorkerWidth)
import Core.Syntax (ProductMarker(..),productMarker)
import Core.Syntax (Core (..), Prog, spineOf)


-- a primitive the unit may name: its arity, the direct C entry a saturated
-- call takes (fpr_prim_fn_<name> for a core primitive, fpr_g_<name>_call<n>
-- for a declared HAL/foreign one of arity up to six; none beyond), and the
-- immortal object its value is (fpr_prim_obj_<name>, fpr_g_<name>; none for
-- the names without one)
data Prim = Prim {primArity :: Int, primEntry :: Maybe String, primObject :: Maybe String}
  deriving (Eq, Show)

data Cx = Cx
  { cxProg :: Prog,
    cxExt :: M.Map String Int,
    cxHal :: M.Map String Prim, -- the primitives: core and declared HAL names (Core.Primitives plus the target's declared HAL table)
    cxPolicy :: Policy,
    cxSelf :: Name,
    cxEntry :: BId,
    cxEntryTys :: [Ty],
    cxResult :: Ty,
    cxSigs :: M.Map Name ([Ty], Ty) -- the scalar workers' raw conventions
  }

type Env = M.Map Name (VId, Ty)

-- the loop region's clock (runtime/fpr.h region_bytes, hart cell 58: directly
-- after the spill cells and stk_lo/stk_span) masked to the tagged Int range;
-- ORegionRoom compares it against a 64 KiB slab (runtime.c FPR_REGION_SLAB)
regionCell :: Int
regionCell = 58
regionMask :: Cx -> Integer
regionMask cx = 2 ^ (wordBits cx - 3) - 1
wordBits :: Cx -> Int
wordBits cx = if policyWidth (cxPolicy cx) == W32 then 32 else 64
regionClock :: Cx -> L VId
regionClock cx = do
  raw <- emit TInt (OHartCell regionCell)
  mask <- emit TInt (OConstInt (regionMask cx))
  emit TInt (OBit BAnd raw mask)

arithOps :: M.Map String ArithOp
arithOps = M.fromList [("+", Add), ("-", Sub), ("*", Mul), ("/", Div)]

cmpOps :: M.Map String CmpOp
cmpOps = M.fromList [("<", Lt), (">", Gt), ("<=", Le), (">=", Ge), ("==", Eq), ("!=", Ne)]

-- an F64 operation or literal the value lowering expands inline: in tail
-- position too it is a value, never a tail call of the C entry
inlineFloat :: Cx -> Env -> Name -> [Expression] -> Bool
inlineFloat cx env h args =
  isPrim cx env h && ((policyWidth (cxPolicy cx) == W32 && literal)
    || (polFloatInline (cxPolicy cx) && policyWidth (cxPolicy cx) == W64 && case map (form env) args of
      [IntegerWord _, IntegerWord _] | h == "f64frombits" -> True
      [IntegerWord _] | h == "f32frombits" -> True
      [_, _] -> M.member h floatBinOps || M.member h floatCmpOps || M.member h float32BinOps || M.member h float32CmpOps
        || M.member h i64ArithOps || M.member h i64BitOps || M.member h i64CmpOps
      _ -> False))
  where literal = case (h,map (form env) args) of
          ("f64frombits",[IntegerWord _,IntegerWord _]) -> True
          ("f32frombits",[IntegerWord _]) -> True
          _ -> False

-- An exact shift of tagged Ints (docs/2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md
-- A7): a << k is a * 2^k and a >> k is floor(a / 2^k), on any Int. The
-- inline path covers a small count and, to the right, a small value that is
-- not negative (the machine's logical shift is then the floor). To the left
-- it is the exact multiplication by 2^k, so a result past the small range
-- promotes. Everything else (a big integer, a negative value shifted right,
-- a large or negative count) is the C entry, with the original values.
exactShift :: Width -> ShiftOp -> Callee -> VId -> VId -> L VId
exactShift width o callee x y = do
  let b = vectorBuilder
      v = ScalarVector.value b
  (join, result) <- ScalarVector.newJoin b TVal
  slow <- ScalarVector.newLabel b
  let guard p = do
        next <- ScalarVector.newLabel b
        ScalarVector.end b (TCondBr p next [] slow [])
        ScalarVector.begin b next []
  v TPred (OIsInt y) >>= guard
  count <- v TInt (OUntag y)
  zero <- v TInt (OConstInt 0)
  v TPred (OCmp Ge count zero) >>= guard
  -- 2^count is a small Int up to here; a right shift by more is the C entry's 0 or -1
  limit <- v TInt (OConstInt (toInteger (intBits width) - 2))
  v TPred (OCmp Le count limit) >>= guard
  fast <- case o of
    Shl -> do
      one <- v TInt (OConstInt 1)
      power <- v TInt (OShift Shl one count)
      tagged <- v TVal (OTag power)
      v TVal (OArithVal Mul x tagged)
    Shr -> do
      v TPred (OIsInt x) >>= guard
      raw <- v TInt (OUntag x)
      v TPred (OCmp Ge raw zero) >>= guard
      shifted <- v TInt (OShift Shr raw count)
      v TVal (OTag shifted)
  ScalarVector.end b (TBr join [fast])
  ScalarVector.begin b slow []
  ScalarVector.rare b slow
  called <- v TVal (OCall callee [x, y])
  ScalarVector.end b (TBr join [called])
  ScalarVector.begin b join [(result, TVal)]
  pure result

-- A right shift of a tagged Int by a literal: a small value is untagged,
-- shifted arithmetically (the floor) and tagged again; a big integer is the
-- C entry, with the original values.
shiftRightBy :: Width -> Int -> Callee -> VId -> VId -> L VId
shiftRightBy _ k callee x y = do
  let b = vectorBuilder
      v = ScalarVector.value b
  (join, result) <- ScalarVector.newJoin b TVal
  slow <- ScalarVector.newLabel b
  next <- ScalarVector.newLabel b
  small <- v TPred (OIsInt x)
  ScalarVector.end b (TCondBr small next [] slow [])
  ScalarVector.begin b next []
  raw <- v TInt (OUntag x)
  shifted <- v TInt (OSarImm raw k)
  fast <- v TVal (OTag shifted)
  ScalarVector.end b (TBr join [fast])
  ScalarVector.begin b slow []
  ScalarVector.rare b slow
  called <- v TVal (OCall callee [x, y])
  ScalarVector.end b (TBr join [called])
  ScalarVector.begin b join [(result, TVal)]
  pure result

vectorBuilder :: ScalarVector.Builder L
vectorBuilder = ScalarVector.Builder emit (fst <$> newBlock []) newBlock1 newBlock open emitDo close chill



-- An element read (`$vec.get`, `$vec.at`, and their names for an Int or a
-- float element) or an in-place store (`Vec.set`, `Vec.put`) of a flat
-- vector, lowered through the handle's view.
data VectorAccess = ReadElement VectorRead.Element Callee Expression Expression | StoreElement VectorRead.Element Callee Expression Expression Expression

vectorAccess :: Cx -> Env -> Core -> Maybe VectorAccess
vectorAccess cx env = expressionAccess cx env . Ownership

expressionAccess :: Cx -> Env -> Expression -> Maybe VectorAccess
expressionAccess cx env e = case form env e of
  Apply hd args | GlobalName h <- form env hd -> vectorAccessOf cx env h args
  _ -> Nothing

-- the name is tested first: this is asked of every application
vectorAccessOf :: Cx -> Env -> Name -> [Expression] -> Maybe VectorAccess
vectorAccessOf cx env h args = case args of
  [index, vec]
    | "$vec." `isPrefixOf` h,
      Just (op, callee) <- scalarVectorCall cx env h 2, op /= VectorRead.Length ->
        Just (ReadElement (VectorRead.peekElement h) callee index vec)
  [index, element, vec]
    | Just (_, typed) <- VectorRead.storeElement h, isPrim cx env h, Just callee <- calleeOf cx h 3,
      ScalarVector.canStore (cxPolicy cx) h callee -> Just (StoreElement typed callee index element vec)
  _ -> Nothing

-- What is known of a handle lives in the environment under the handle's
-- value, so it is visible exactly where that value is: a scope the defining
-- blocks dominate. A view part is the IR's pure operation, made on first use.
-- The element kind is what a typed read of the handle said; a store, which
-- carries no type here, uses it.
factName :: String -> VId -> Name
factName fact (VId n) = "\0vector." ++ fact ++ "." ++ show n

viewPart :: Env -> VId -> ViewPart -> L (Env, VId)
viewPart env vec part = case M.lookup name env of
  Just (v, _) -> pure (env, v)
  Nothing -> do
    v <- emit ty (OVectorView part vec)
    pure (M.insert name (v, ty) env, v)
  where
    name = factName (show part) vec
    ty = if part == ViewBase then TAddr else TInt

elementKind :: Env -> VId -> VectorRead.Element
elementKind env vec
  | M.member (factName "int" vec) env = VectorRead.IntElement
  | M.member (factName "float" vec) env = VectorRead.FloatElement
  | otherwise = VectorRead.AnyElement

withElement :: VectorRead.Element -> VId -> Env -> Env
withElement element vec env = case element of
  VectorRead.IntElement -> M.insert (factName "int" vec) (vec, TVal) env
  VectorRead.FloatElement -> M.insert (factName "float" vec) (vec, TVal) env
  VectorRead.AnyElement -> env

viewOf :: Env -> VectorRead.Element -> VId -> L (Env, ScalarVector.View)
viewOf env element vec = case element of
  VectorRead.IntElement -> do
    (env1, count) <- viewPart env vec ViewIntLength
    (env2, base) <- viewPart env1 vec ViewBase
    pure (env2, ScalarVector.Ints count base)
  VectorRead.FloatElement -> do
    (env1, count) <- viewPart env vec ViewFloatLength
    (env2, base) <- viewPart env1 vec ViewBase
    pure (env2, ScalarVector.Floats count base)
  VectorRead.AnyElement -> do
    (env1, count) <- viewPart env vec ViewLength
    (env2, base) <- viewPart env1 vec ViewBase
    (env3, flag) <- viewPart env2 vec ViewInteger
    pure (env3, ScalarVector.Mixed count base flag)

lowerVector :: Cx -> Env -> VectorAccess -> L (Env, (VId, Ty))
lowerVector cx env access = case access of
  ReadElement typed callee index vec -> do
    i <- indexOf index
    handle <- emitValue cx env vec >>= asVal
    let element = if typed == VectorRead.AnyElement then elementKind env handle else typed
    (env', view) <- viewOf (withElement element handle env) element handle
    result <- ScalarVector.lowerElement vectorBuilder callee view i handle
    pure (env', result)
  StoreElement typed callee index element vec -> do
    i <- indexOf index
    value <- emitValue cx env element >>= \case
      (v, TInt) -> pure (Left v)
      r -> Right <$> asVal r
    handle <- emitValue cx env vec >>= asVal
    let kind = if typed == VectorRead.AnyElement then elementKind env handle else typed
    (env', view) <- viewOf (withElement kind handle env) kind handle
    ScalarVector.lowerStore vectorBuilder callee view i value handle
    pure (env', (handle, TVal))
  where
    indexOf index = emitValue cx env index >>= \case
      (v, TInt) -> pure (ScalarVector.Raw v)
      r -> ScalarVector.Tagged <$> asVal r

-- std/hashmap's trie node read or written by field number (runtime.c
-- g_nodeGet, g_nodeSet; only std/hashmap may name them). Inline it is the
-- runtime's one guard, the field number below 64, then the word at that
-- field; a number outside goes to the C entry, which traps by name.
nodeAccess :: Cx -> Env -> Name -> [Expression] -> Maybe (Callee, Expression, Expression, Maybe Expression)
nodeAccess cx env h args
  | h /= "nodeGet" && h /= "nodeSet" = Nothing
  | policyWidth (cxPolicy cx) /= W64 || polProfile (cxPolicy cx) `notElem` [HostedBase, QosApp]
    || not (polVectorFast (cxPolicy cx)) = Nothing
  | otherwise = case args of
      [index, cell] | h == "nodeGet", Just callee <- entry "nodeGet" 2 -> Just (callee, index, cell, Nothing)
      [index, cell, value] | h == "nodeSet", Just callee <- entry "nodeSet" 3 -> Just (callee, index, cell, Just value)
      _ -> Nothing
  where
    entry h n
      | isPrim cx env h, Just callee <- calleeOf cx h n,
        calleeKind callee == Foreign ("fpr_g_" ++ mangleName h ++ "_call" ++ show n),
        calleeResult callee == TVal, calleeParams callee == replicate n TVal = Just callee
      | otherwise = Nothing

lowerNode :: Cx -> Env -> Callee -> Expression -> Expression -> Maybe Expression -> L (VId, Ty)
lowerNode cx env callee index cell stored = do
  number <- emitValue cx env index
  node <- emitValue cx env cell >>= asVal
  value <- traverse (\x -> emitValue cx env x >>= asVal) stored
  (join, result) <- newBlock1 TVal
  (slow, _) <- newBlock []
  chill slow
  let guard p = do
        (next, _) <- newBlock []
        close (TCondBr p next [] slow [])
        open next []
  i <- case number of
    (v, TInt) -> pure v
    boxed -> do
      b <- asVal boxed
      emit TPred (OIsInt b) >>= guard
      emit TInt (OUntag b)
  zero <- emit TInt (OConstInt 0)
  emit TPred (OCmp Ge i zero) >>= guard
  limit <- emit TInt (OConstInt 64)
  emit TPred (OCmp Lt i limit) >>= guard
  address <- emit TAddr (OAddress node)
  field <- emit TAddr (OIndex address i)
  case value of
    Nothing -> emit TVal (OLoad TVal field 8) >>= \v -> close (TBr join [v])
    Just v -> emitDo (OStore TVal field 8 v) >> close (TBr join [node])
  open slow []
  boxed <- asVal number
  answer <- emit TVal (OCall callee ([boxed, node] ++ maybe [] pure value))
  close (TBr join [answer])
  open join [(result, TVal)]
  pure (result, TVal)

scalarVectorCall :: Cx -> Env -> Name -> Int -> Maybe (VectorRead.Read,Callee)
scalarVectorCall cx env name count
  | not (isPrim cx env name)=Nothing
  | otherwise=do
      op<-VectorRead.fromPeekName name
      callee<-calleeOf cx name count
      if count==VectorRead.indexArity op+1 && ScalarVector.canRead (cxPolicy cx) op callee
        then Just (op,callee) else Nothing

-- the F64 operators lowered inline on the 64-bit word (no runtime call)
floatBinOps :: M.Map String FloatOp
floatBinOps = M.fromList [("F64.+", FAdd), ("F64.-", FSub), ("F64.*", FMul), ("F64./", FDiv)]

floatCmpOps :: M.Map String CmpOp
floatCmpOps = M.fromList [("F64.<", Lt), ("F64.>", Gt), ("F64.<=", Le), ("F64.>=", Ge), ("F64.==", Eq), ("F64.!=", Ne)]

-- the F32 operators lowered inline on the word's low 32 bits
float32BinOps :: M.Map String FloatOp
float32BinOps = M.fromList [("F32.+", FAdd), ("F32.-", FSub), ("F32.*", FMul), ("F32./", FDiv)]

float32CmpOps :: M.Map String CmpOp
float32CmpOps = M.fromList [("F32.<", Lt), ("F32.>", Gt), ("F32.<=", Le), ("F32.>=", Ge), ("F32.==", Eq), ("F32.!=", Ne)]

-- the bitwise primitives lowered inline (their C entries: runtime/bits.c);
-- a declared HAL name of arity two, never shadowed, is the operation
bitOps :: M.Map String BitOp
bitOps = M.fromList [(bitName o, o) | o <- [minBound .. maxBound]]

shiftOps :: M.Map String ShiftOp
shiftOps = M.fromList [(shiftName o, o) | o <- [minBound .. maxBound]]

workerPrefix :: String
workerPrefix = "$worker.scalar."

-- runtime/fpr.h: an I64 box is a T_BITS cell of variant 4 (fpr_num64_t)
i64BoxTid, i64BoxVariant :: Int
i64BoxTid = 9004
i64BoxVariant = 4

-- the I64 operators lowered on the raw words (C6 stage 3d); / and % stay C
i64ArithOps :: M.Map String ArithOp
i64ArithOps = M.fromList [("I64.+", Add), ("I64.-", Sub), ("I64.*", Mul)]

i64BitOps :: M.Map String BitOp
i64BitOps = M.fromList [("I64.and", BAnd), ("I64.or", BOr), ("I64.xor", BXor)]

i64CmpOps :: M.Map String CmpOp
i64CmpOps = M.fromList [("I64.<", Lt), ("I64.>", Gt), ("I64.<=", Le), ("I64.>=", Ge), ("I64.==", Eq), ("I64.!=", Ne)]

-- an I64 box's bits (fpr_num64_t: header, width, then the value at 16)
i64Bits :: VId -> L VId
i64Bits box = do
  addr <- emit TAddr (OAddress box)
  emit TVal (OLoad TVal addr 16)

-- a fresh I64 box around raw bits, inline (the constructor path's bump)
i64Box :: VId -> L VId
i64Box bits = do
  width <- emit TVal (OBits 64)
  emit TVal (OMake i64BoxTid i64BoxVariant [width, bits])

scalarPrefix :: String
scalarPrefix = "$scalar."

-- Content-addressed nominal ADTs (Compiler.DataLayout.tidFor: 0x20000000 ..
-- 0x7EFFFFFF) and the builtin sum types List (2) and Result (3) have
-- disjoint type IDs from record shapes (0x00010000 .. 0x0FF0FFFF) and
-- single-constructor tuples (4, 5, 10..14, 0x10000000+). A scrutinee
-- tested by CTagEq at these nominal sum types is statically typed as
-- that type, but the type is not a promise: `receive` (and the rest of
-- the message primitives) return whatever was sent, typed by its use, and
-- std/mvu's port relies on a mismatched message falling through to `_`.
-- So OVariantTest still rejects an Int and checks the type_id; it only
-- compares type_id and variant as one 64-bit header word.
isStaticNominalTid :: Int -> Bool
isStaticNominalTid t = t == 2 || t == 3 || (t >= 0x20000000 && t < 0x7F000000)

-- The producer's ordered signatures survive normalization and reuse.
-- Unsupported kinds remain absent, causing explicit worker fallback.
-- The policy says which profile's entry sequence the IR states; a profile
-- M2 does not implement refuses every function by name (Codegen.Policy).
-- `prog` is the whole program the unit was compiled from, for lookups (a
-- nullary constructor or a callee elided from this unit because a shared
-- unit emits it is still known);
-- `emitted` are the functions this unit emits, the ones lowered.
lowerProgram :: Policy -> ScalarSignatures -> Prog -> Prog -> M.Map String Int -> M.Map String Prim -> (Program, [(Name, Reason)])
lowerProgram policy workerSigs prog emitted ext hal =
  let sigs = M.mapMaybe convert workerSigs
      convert (ps, r) = (,) <$> traverse kindTy ps <*> kindTy r
      kindTy KI = Just TInt
      kindTy KB = Just TVal
      kindTy _ = Nothing
      results = case validatePolicy policy of
        Left why -> [(n, Left why) | n <- M.keys emitted]
        Right () -> [(n, lowerFn policy sigs prog ext hal n def) | (n, def) <- M.toList emitted]
   in (M.fromList [(n, f) | (n, Right f) <- results], [(n, r) | (n, Left r) <- results])

lowerFn :: Policy -> M.Map Name ([Ty], Ty) -> Prog -> M.Map String Int -> M.Map String Prim -> Name -> ([Name], Core) -> Either Reason Fn
lowerFn policy sigs prog ext hal name (params, body) =
  lowerEntry policy sigs prog ext hal name params (\cx pvs -> lowerTail cx (M.fromList (zip params pvs)) body)

-- The entry sequence every lowering shares: the parameters, the entry block,
-- the policy's headroom check and fuel tick, then the body in tail position.
lowerEntry :: Policy -> M.Map Name ([Ty], Ty) -> Prog -> M.Map String Int -> M.Map String Prim -> Name -> [Name]
           -> (Cx -> [(VId, Ty)] -> L ()) -> Either Reason Fn
lowerEntry policy sigs prog ext hal name params lowerBody
  | Left why <- validatePolicy policy = Left why
  | length params > arityCeiling = Left ("arity above " ++ show arityCeiling ++ " (eight registers and the hart spill cells)")
  | workerPrefix `isPrefixOf` name, M.notMember name sigs = Left "a scalar worker without representation metadata"
  | length ptys /= length params = Left "worker representation metadata has the wrong arity"
  | otherwise = placeTicks policy . formSelfLoop policy <$>
      buildFunction policy name (zip params ptys) rty
        (\entry -> lowerBody (Cx prog ext hal policy name entry ptys rty sigs))
  where
    (ptys, rty0) = M.findWithDefault (map (const TVal) params, TVal) name sigs
    rty = maybe rty0 TProduct (productWorkerWidth name)

-- Private names for product components, inaccessible from source identifiers.
productField :: Name -> Int -> Name
productField x i = x ++ "$result" ++ show i

-- the convention of a known callee
calleeOf :: Cx -> Name -> Int -> Maybe Callee
calleeOf cx h n
  | n > arityCeiling = Nothing -- no convention beyond the spill cells; refused as an over-saturated application
  | workerPrefix `isPrefixOf` h, M.notMember h (cxSigs cx) = Nothing
  | Just (pts, _) <- M.lookup h (cxSigs cx), length pts /= n = Nothing
  | Just (ps, _) <- M.lookup h (cxProg cx), length ps == n =
      let (pts, r) = M.findWithDefault (map (const TVal) ps, TVal) h (cxSigs cx)
       in Just (Callee h Local pts (maybe r TProduct (productWorkerWidth h)))
  -- Ownership lowering introduces a closed set of consuming C adapters.
  -- Local source definitions still win; these calls have runtime costs,
  -- and never become generated-code fuel boundaries.
  | polProfile (cxPolicy cx) == BuiltinArc, "$arc." `isPrefixOf` h,
    Just a <- M.lookup h (cxExt cx), a == n =
      Just (Callee h (Foreign (functionSymbol h)) (replicate n TVal) TVal)
  -- a product-return twin of another unit answers in registers as it does at home
  | Just a <- M.lookup h (cxExt cx), a == n = Just (Callee h Imported (replicate n TVal) (maybe TVal TProduct (productWorkerWidth h)))
  -- a primitive with a direct C entry: `fpr_prim_fn_<name>` for a core
  -- primitive and `fpr_g_<name>_call<n>` for a declared HAL/foreign one;
  -- the names lowered inline ($arc.*, $scalar.*, the integer operators)
  -- are not calls and stay refused here
  | M.notMember h (cxProg cx), Just (Prim a (Just sym) _) <- M.lookup h (cxHal cx), a == n, kernelPrefix `isPrefixOf` h = Just (Callee h (Generated sym) (replicate n TVal) TVal)
  -- Private indexed accesses are checked C entries in the manual builtin
  -- runtime, produced only after the address-identity proof in Codegen.
  | polProfile (cxPolicy cx) `elem` [Builtin,Builtin32], "$mem." `isPrefixOf` h,
    M.notMember h (cxProg cx), Just (Prim a (Just sym) _) <- M.lookup h (cxHal cx), a == n =
      Just (Callee h (Foreign sym) (replicate n TVal) TVal)
  | M.notMember h (cxProg cx), Just (Prim a (Just sym) _) <- M.lookup h (cxHal cx), a == n, foreignName h = Just (Callee h (Foreign sym) (replicate n TVal) TVal)
  | otherwise = Nothing

-- a vector-specialisation site the native selector rewrote into a call of
-- its typed kernel (Codegen.nativeSelect, Codegen.Kernel); the kernel takes and
-- returns tagged words in the generated-code ABI
kernelPrefix :: String
kernelPrefix = "$vkernel:"

foreignName :: Name -> Bool
foreignName h = not (any (`isPrefixOf` h) expanded) && h `notElem` inlined
  where
    -- the families lowered in place or routed elsewhere (their slow
    -- paths and guards are generated code, not a C call):
    -- the builtin adapters, the scalar workers' raw forms, the indexed
    -- memory forms, link-time symbols and the inlined entry tick. F64/F32 use the declared runtime V ABI, not raw FP registers.
    -- A `$`-name outside them ($receiveLoop, $vec.at/get/len)
    -- is a direct C entry
    expanded = ["$arc.", "$scalar.", "$mem.", "$sym.", "$trmc.", entryTickName]
    -- the plain names lowered in place (arithOps, cmpOps, bitOps, shiftOps, the string primitives, deprecated int bounds)
    inlined = ["+", "-", "*", "/", "<", ">", "<=", ">=", "==", "!=", "charAt", "strlen", "intMin", "intMax", "band", "bor", "bxor", "BITSHIFTL", "BITSHIFTR"]

-- a head is a primitive only when nothing shadows it
isPrim :: Cx -> Env -> Name -> Bool
isPrim cx env h = M.notMember h env && M.notMember h (cxProg cx) && M.notMember h (cxExt cx)

coerce :: (VId, Ty) -> Ty -> L VId
coerce (v, t) want
  | t == want = pure v
  | otherwise = case (t, want) of
      (TInt, TVal) -> emit TVal (OTag v)
      (TPred, TVal) -> emit TVal (OBoolOf v)
      (TVal, TInt) -> emit TInt (OUntag v)
      (TVal, TPred) -> emit TPred (OTruth v)
      _ -> refuse ("a " ++ show t ++ " where a " ++ show want ++ " is needed")

asVal, asInt, asPred :: (VId, Ty) -> L VId
asVal x = coerce x TVal
asInt x = coerce x TInt
asPred x = coerce x TPred

-- the join type of two arms
unify :: Ty -> Ty -> Ty
unify a b
  | a == b = a
  | otherwise = TVal

-- A declared fused HAL entry opts the unit into direct outgoing construction.
-- Preserve the ordinary argument order and leave every shadowed name alone.
fusedSend :: Cx -> Env -> Name -> [Expression] -> Maybe Expression
fusedSend cx env "send" [target,payload]
  | polProfile (cxPolicy cx) == HostedBase, isPrim cx env "send",
    Just (Prim 2 (Just "fpr_g_send_call2") _) <- M.lookup "send" (cxHal cx) =
      case form env payload of
        Apply hd [left,right] | GlobalName "strcat" <- form env hd, isPrim cx env "strcat" ->
          combine "Sys.sendConcat" "fpr_g_Sys_x2esendConcat_call3" left right
        Construct 4 0 [left,right] ->
          combine "Sys.sendIntPair" "fpr_g_Sys_x2esendIntPair_call3" left right
        _ -> Nothing
  where
    combine name symbol left right
      | isPrim cx env name, Just (Prim 3 (Just entry) _) <- M.lookup name (cxHal cx),
        entry == symbol = Just (Direct name [target,left,right])
      | otherwise = Nothing
fusedSend _ _ _ _ = Nothing

-- Both inputs retain their original operand tree for layout-sensitive intrinsics.
-- Checked locals and built-in pattern comparisons keep their resolved meaning.
data Expression = Ownership Core | Planned Plan.TE | Direct Name [Expression]
data Form
  = LocalWord Name (VId,Ty) | GlobalName Name | MissingLocal
  | IntegerWord Integer | StringWord String | Construct Int Int [Expression]
  | Project Int Expression | TagTest Int Int Expression | EqualLiteral Expression Expression
  | Binding Name Expression Expression | Branch Expression Expression Expression
  | Trap String | Tick | Lambda | Apply Expression [Expression]

form :: Env -> Expression -> Form
form _ (Direct name args) = Apply (Planned (Plan.PGlobal name)) args
form env (Ownership e) = case e of
  CVar n -> maybe (GlobalName n) (LocalWord n) (M.lookup n env)
  CInt n -> IntegerWord n
  CStr s -> StringWord s
  CMk t v fs -> Construct t v (map Ownership fs)
  CProj i x -> Project i (Ownership x)
  CTagEq t v x -> TagTest t v (Ownership x)
  CLet n a b -> Binding n (Ownership a) (Ownership b)
  CIf c t f -> Branch (Ownership c) (Ownership t) (Ownership f)
  CErr msg -> Trap msg
  CLam {} -> Lambda
  CApp {} -> let (h,args) = spineOf e in Apply (Ownership h) (map Ownership args)
form env (Planned e) = case e of
  Plan.PRef k -> let n = Plan.keyName k in maybe MissingLocal (LocalWord n) (M.lookup n env)
  Plan.PGlobal n -> GlobalName n
  Plan.PInt n -> IntegerWord n
  Plan.PStr s -> StringWord s
  Plan.PBool b -> Construct 1 (if b then 1 else 0) []
  Plan.PMk t v fs -> Construct t v (map Planned fs)
  Plan.PProj i x -> Project i (Planned x)
  Plan.PTag t v x -> TagTest t v (Planned x)
  Plan.PEqInt x n -> EqualLiteral (Planned x) (Planned (Plan.PInt n))
  Plan.PLet k a b -> Binding (Plan.keyName k) (Planned a) (Planned b)
  Plan.PIf c t f -> Branch (Planned c) (Planned t) (Planned f)
  Plan.PErr msg -> Trap msg
  Plan.PTick -> Tick
  Plan.PLam {} -> Lambda
  Plan.PApp h args -> Apply (Planned (Plan.PGlobal h)) (map Planned args)
  Plan.PCall headPlan args -> plannedCall headPlan args
  Plan.PList [] -> GlobalName "Nil"
  Plan.PList (x:xs) -> named "Cons" [x,Plan.PList xs]
  Plan.PStrEq x str -> EqualLiteral (Planned x) (Planned (Plan.PStr str))
  where
    named h args = Apply (Planned (Plan.PGlobal h)) (map Planned args)
    plannedCall (Plan.PCall h prefix) rest = plannedCall h (prefix ++ rest)
    plannedCall (Plan.PApp h prefix) rest = plannedCall (Plan.PGlobal h) (prefix ++ rest)
    plannedCall h [] = form env (Planned h)
    plannedCall h args = Apply (Planned h) (map Planned args)

lowerTail :: Cx -> Env -> Core -> L ()
lowerTail cx env = emitTail cx env . Ownership

lowerPlanTail :: Cx -> Env -> Plan.TE -> L ()
lowerPlanTail cx env = emitTail cx env . Planned

emitTail :: Cx -> Env -> Expression -> L ()
emitTail cx env expr = ended (go (form env expr)) >> pure ()
  where
    go node = case node of
      Binding n a b -> bindExpression cx env n a >>= \env' -> emitTail cx env' b
      Branch c t f -> condition cx env c >>= \p -> branchTail p (emitTail cx env t) (emitTail cx env f)
      Trap msg -> close (TUnreachable msg)
      GlobalName h | Just term <- nullaryTail cx h -> close term
      Construct _ _ fields | TProduct n <- cxResult cx, length fields == n ->
        mapM (\e -> emitValue cx env e >>= asVal) fields >>= close . TRetProduct
      Apply hd args
        | GlobalName h <- form env hd, Just fused <- fusedSend cx env h args -> emitTail cx env fused
        | GlobalName h <- form env hd,
          not (null args), not (inlineFloat cx env h args),
          scalarVectorCall cx env h (length args) == Nothing,
          Nothing <- vectorAccessOf cx env h args, Nothing <- nodeAccess cx env h args,
          Just callee <- calleeOf cx h (length args) ->
            directTail cx callee (mapM (emitValue cx env) args) (valueForm cx env node)
      _ | TProduct width <- cxResult cx ->
            lowerProduct cx env width expr >>= close . TRetProduct
        | otherwise -> valueForm cx env node >>= flip coerce (cxResult cx) >>= close . TRet

bindExpression :: Cx -> Env -> Name -> Expression -> L Env
bindExpression cx env n rhs = bindWith cx env n rhs (emitValue cx env rhs)

condition :: Cx -> Env -> Expression -> L VId
condition cx env expr = emitValue cx env expr >>= asPred

-- a let binder: a local alias shares the value; anything else is lowered
lowerBind :: Cx -> Env -> Name -> Core -> L Env
lowerBind cx env x = bindExpression cx env x . Ownership

-- Ownership Core and checked expression plans use the same binding and
-- fact environment. Only the ordinary RHS needs its source-specific emitter.
bindValue :: Cx -> Env -> Name -> Core -> L (VId,Ty) -> L Env
bindValue cx env x = bindWith cx env x . Ownership

bindWith :: Cx -> Env -> Name -> Expression -> L (VId,Ty) -> L Env
bindWith cx env x a ordinary = case form env a of
  -- an element read or store keeps the handle's flat view for the body
  Apply hd args | GlobalName h <- form env hd, Just access <- vectorAccessOf cx env h args -> do
        (env', result) <- lowerVector cx env access
        pure (M.insert x result env')
  LocalWord y b ->
    pure $ case snd b of
      TProduct n -> M.union (M.fromList
        [(productField x i, value) | i <- [0..n-1], Just value <- [M.lookup (productField y i) env]]) (M.insert x b env)
      _ -> M.insert x b env
  -- Calls, explicit packs and product joins carry a checked private width.
  _ | Just n <- expressionWidth cx env a -> do
        fields <- lowerProduct cx env n a
        case fields of
          first:_ -> pure (M.union (M.fromList (zipWith (\i v -> (productField x i, (v, TVal))) [0..] fields))
            (M.insert x (first, TProduct n) env))
          _ -> refuse "internal: empty product packet"
  _ -> do
    r <- ordinary
    pure (M.insert x r env)

-- Product values exist only in the environment as separately defined words.
-- A join carries all fields as block arguments; it never allocates a cell.
productWidth :: Cx -> Env -> Core -> Maybe Int
productWidth cx env = expressionWidth cx env . Ownership

expressionWidth :: Cx -> Env -> Expression -> Maybe Int
expressionWidth cx env expr = case form env expr of
  LocalWord _ (_,TProduct n) -> Just n
  Binding x a b ->
    let ty = maybe TVal TProduct (expressionWidth cx env a)
    in expressionWidth cx (M.insert x (VId (-1),ty) env) b
  Branch _ a b -> case (expressionWidth cx env a,expressionWidth cx env b) of
    (Just n,Just m) | n == m -> Just n
    (Just n,Nothing) | traps b -> Just n
    (Nothing,Just n) | traps a -> Just n
    _ -> Nothing
  Apply hd args | GlobalName h <- form env hd -> call h (length args)
  GlobalName h -> call h 0
  _ -> Nothing
  where
    traps e = case form env e of
      Trap _ -> True
      Binding _ _ b -> traps b
      Branch _ a b -> traps a && traps b
      _ -> False
    call h count = case productMarker h of
      Just (PackWords n) | count == n -> Just n
      Just (JoinWords n) | count == 1 -> Just n
      Just _ -> Nothing
      Nothing | Just n <- productWorkerWidth h, Just c <- calleeOf cx h count,
                calleeResult c == TProduct n -> Just n
      Nothing -> Nothing

lowerProduct :: Cx -> Env -> Int -> Expression -> L [VId]
lowerProduct cx env width expr = case form env expr of
  LocalWord x (_,TProduct n) | n==width ->
    mapM (\i -> maybe (refuse "internal: incomplete product binding") (pure . fst) (M.lookup (productField x i) env)) [0..width-1]
  Binding x a b -> bindExpression cx env x a >>= \env' -> lowerProduct cx env' width b
  Trap msg -> close (TUnreachable msg) >> throwError ()
  Construct _ _ fields | length fields==width -> mapM (\e -> emitValue cx env e >>= asVal) fields
  Branch c t f -> do
    predicate <- condition cx env c
    (yes,_) <- newBlock []
    (no,_) <- newBlock []
    close (TCondBr predicate yes [] no [])
    open yes []
    a <- ended (lowerProduct cx env width t)
    sa <- traverse (const suspend) a
    open no []
    b <- ended (lowerProduct cx env width f)
    sb <- traverse (const suspend) b
    case (a,b,sa,sb) of
      (Just vs,Nothing,Just block,_) -> resume block >> pure vs
      (Nothing,Just vs,_,Just block) -> resume block >> pure vs
      (Just vs,Just ws,Just ba,Just bb) -> do
        (join,values) <- newBlock (replicate width TVal)
        resume ba >> close (TBr join vs)
        resume bb >> close (TBr join ws)
        open join (zip values (repeat TVal))
        pure values
      (Nothing,Nothing,_,_) -> throwError ()
      _ -> refuse "internal: inconsistent product branch termination"
  Apply hd args | GlobalName h <- form env hd -> call h args
  GlobalName h -> call h []
  _ -> refuse "unsupported private product value"
  where
    call h args = case productMarker h of
      Just (PackWords n) | n==width, length args==width -> mapM (\e -> emitValue cx env e >>= asVal) args
      Just (JoinWords n) | n==width, [body]<-args -> lowerProduct cx env width body
      Just _ -> refuse "private product marker has an inconsistent width"
      Nothing | Just c <- calleeOf cx h (length args), calleeResult c==TProduct width -> do
        values <- mapM (emitValue cx env) args
        passed <- mapM (uncurry coerce) (zip values (calleeParams c))
        first <- emit TVal (OCallProduct c passed)
        rest <- mapM (emit TVal . OResult) [1..width-1]
        pure (first:rest)
      Nothing | Just _ <- calleeOf cx h (length args) -> emitValue cx env expr >>= unpackProduct (TProduct width)
      _ -> refuse "a product value requires a private product entry"

-- A function that answers its product in registers may still end in a value
-- held whole: a region exit copies one value out (a twin that placement gave
-- a region), or a call of a function without a private entry. The fields are
-- read from it.
wholeFor :: Ty -> Ty -> Bool
wholeFor (TProduct _) TVal = True
wholeFor _ _ = False

unpackProduct :: Ty -> (VId, Ty) -> L [VId]
unpackProduct result r = case result of
  TProduct n -> do
    v <- asVal r
    mapM (\i -> emit TVal (OField i v)) [0 .. n - 1]
  _ -> refuse "internal: a whole value for a function that answers one"

-- Both expression representations supply computations for the operands.
-- These builders own evaluation order, branch termination and result ABI.
branchBlocks :: VId -> L (BId,BId)
branchBlocks p = do
  (bt, _) <- newBlock []
  (bf, _) <- newBlock []
  close (TCondBr p bt [] bf [])
  pure (bt,bf)

branchTail :: VId -> L () -> L () -> L ()
branchTail p yes no = do
  (bt,bf) <- branchBlocks p
  open bt [] >> yes
  open bf [] >> no

branchValue :: VId -> L (VId,Ty) -> L (VId,Ty) -> L (VId,Ty)
branchValue p yes no = do
  (bt,bf) <- branchBlocks p
  open bt []
  rt <- ended yes
  st <- traverse (const suspend) rt
  open bf []
  rf <- ended no
  sf <- traverse (const suspend) rf
  case (rt, rf, st, sf) of
    -- a dead arm closed its block with the trap: the live arm's block
    -- simply continues, no join is needed
    (Just r, Nothing, Just c', _) -> resume c' >> pure r
    (Nothing, Just r, _, Just c') -> resume c' >> pure r
    (Just r1, Just r2, Just c1, Just c2) -> do
      let jty = unify (snd r1) (snd r2)
      (bj, vj) <- newBlock1 jty
      resume c1
      vt <- coerce r1 jty
      close (TBr bj [vt])
      resume c2
      vf <- coerce r2 jty
      close (TBr bj [vf])
      open bj [(vj, jty)]
      pure (vj, jty)
    (Nothing, Nothing, _, _) -> throwError ()
    _ -> refuse "internal: inconsistent branch termination"

-- ARC evaluates a nullary definition at a tail boundary. A constructor
-- singleton is an immortal value and must follow ordinary value lowering.
nullaryTail :: Cx -> Name -> Maybe Term
nullaryTail cx name
  | polProfile (cxPolicy cx) /= BuiltinArc = Nothing
  | Just ([],CMk _ _ []) <- M.lookup name (cxProg cx) = Nothing
  | otherwise = do
      callee <- calleeOf cx name 0
      pure (if name == cxSelf cx then TBr (cxEntry cx) [] else TTailCall callee [])

-- A boxed answer to a product-returning caller has to be unpacked here.
-- Otherwise the caller can transfer directly, including a self loop.
directTail :: Cx -> Callee -> L [(VId,Ty)] -> L (VId,Ty) -> L ()
directTail cx callee arguments boxed
  | calleeName callee /= cxSelf cx, wholeFor (cxResult cx) (calleeResult callee) =
      boxed >>= unpackProduct (cxResult cx) >>= close . TRetProduct
  | otherwise = arguments >>= tailCall cx callee

tailCall :: Cx -> Callee -> [(VId,Ty)] -> L ()
tailCall cx c as =
  if calleeName c == cxSelf cx
    then do
      as' <- mapM (uncurry coerce) (zip as (cxEntryTys cx))
      close (TBr (cxEntry cx) as')
    else do
      when (calleeResult c /= cxResult cx) $ refuse ("a tail call to " ++ calleeName c ++ " answers " ++ show (calleeResult c) ++ ", this function " ++ show (cxResult cx))
      as' <- mapM (uncurry coerce) (zip as (calleeParams c))
      close (TTailCall c as')

callValueWith :: Callee -> L [(VId,Ty)] -> L (VId,Ty)
callValueWith c arguments = do
  case calleeResult c of
    TProduct _ -> refuse ("a product worker call " ++ calleeName c ++ " outside a let binding")
    _ -> pure ()
  as <- arguments
  words' <- mapM (uncurry coerce) (zip as (calleeParams c))
  v <- emit (calleeResult c) (OCall c words')
  pure (v, calleeResult c)

applyValue :: (VId,Ty) -> [L (VId,Ty)] -> L (VId,Ty)
applyValue hd args = do
  f <- asVal hd
  as <- mapM (>>= asVal) args
  v <- emit TVal (OApply f as)
  pure (v,TVal)

integerValue :: Policy -> Integer -> L (VId,Ty)
integerValue policy n
  | intFitsWidth (policyWidth policy) n = (\v -> (v,TInt)) <$> emit TInt (OConstInt n)
  | otherwise = (\v -> (v,TVal)) <$> emit TVal (OBigInt n)

tagValue :: Policy -> Int -> Int -> (VId,Ty) -> L (VId,Ty)
tagValue policy tid variant value@(x,ty) = do
  p <- case (tid,ty,variant) of
    (1,TPred,1) -> pure x
    (1,TPred,0) -> emit TPred (ONot x)
    _ -> do
      v <- asVal value
      let test = if polTypedCase policy && isStaticNominalTid tid then OVariantTest else OTagTest
      emit TPred (test tid variant v)
  pure (p,TPred)

exactArithmetic :: ArithOp -> L (VId,Ty) -> L (VId,Ty) -> L (VId,Ty)
exactArithmetic op left right = do
  x <- left >>= asVal
  y <- right >>= asVal
  v <- emit TVal (OArithVal op x y)
  pure (v,TVal)

compareValues :: CmpOp -> (VId,Ty) -> (VId,Ty) -> L (VId,Ty)
compareValues o ra rb = do
  p <- case (o, snd ra, snd rb) of
    (Eq, ta, tb) | ta /= TInt || tb /= TInt -> deep True ra rb
    (Ne, ta, tb) | ta /= TInt || tb /= TInt -> deep False ra rb
    (_, TInt, TInt) -> emit TPred (OCmp o (fst ra) (fst rb))
    _ -> do
      x <- asVal ra
      y <- asVal rb
      emit TPred (OCmpVal o x y)
  pure (p, TPred)
  where
    deep eq a b = do
      x <- asVal a
      y <- asVal b
      emit TPred (OEqVal eq x y)

-- a name no local binds: a nullary constructor or definition, a function's
-- static PAP, or a primitive's object
lowerGlobal :: Cx -> Name -> L (VId, Ty)
lowerGlobal cx x
    | polProfile (cxPolicy cx) == BuiltinArc, "$sym." `isPrefixOf` x = symbolValue (drop 5 x)
    | Just ([], CMk t v []) <- M.lookup x (cxProg cx) = nullaryValue t v
    -- a nullary definition is evaluated by a call (`fpr_fn_<x>`)
    | Just ([], _) <- M.lookup x (cxProg cx) = callValue (Callee x Local [] TVal)
    | Just 0 <- M.lookup x (cxExt cx) = callValue (Callee x Imported [] TVal)
    -- a function value is its static PAP (`la a0, fpr_obj_<x>`); a private
    -- worker has none (Codegen.objFor)
    | M.member x (cxProg cx) || M.member x (cxExt cx) =
        if workerPrefix `isPrefixOf` x || "$worker." `isPrefixOf` x
          then refuse ("the function value of the private worker `" ++ x ++ "`")
          else (\v -> (v, TVal)) <$> emit TVal (OFunValue x)
    -- a core primitive's object or a declared HAL contract (`la a0,
    -- fpr_prim_obj_<x>` / `la a0, fpr_g_<x>`); other names have no object
    | Just (Prim _ _ (Just sym)) <- M.lookup x (cxHal cx) = symbolValue sym
    | otherwise = refuse ("the primitive or HAL value `" ++ x ++ "`")
  where
    callValue c = (\v -> (v, TVal)) <$> emit TVal (OCall c [])
    symbolValue sym = (\v -> (v, TVal)) <$> emit TVal (OSymbol sym)

nullaryValue :: Int -> Int -> L (VId, Ty)
nullaryValue t v = (\x -> (x, TVal)) <$> emit TVal (ONullary t v)

-- a primitive name nothing in the program or the imports shadows
isPrimName :: Cx -> Name -> Bool
isPrimName cx h = M.notMember h (cxProg cx) && M.notMember h (cxExt cx)

-- value position: the natural representation of the expression
lowerVal :: Cx -> Env -> Core -> L (VId, Ty)
lowerVal cx env = emitValue cx env . Ownership

emitValue :: Cx -> Env -> Expression -> L (VId,Ty)
emitValue cx env expr = valueForm cx env (form env expr)

valueForm :: Cx -> Env -> Form -> L (VId,Ty)
valueForm cx env node = case node of
  LocalWord _ r -> pure r
  GlobalName n -> lowerGlobal cx n
  MissingLocal -> refuse "typed lowering: an unbound local"
  IntegerWord n -> integerValue (cxPolicy cx) n
  StringWord s -> (\v -> (v,TVal)) <$> emit TVal (OString s)
  Construct t v [] -> nullaryValue t v
  Construct t v fields -> do
    values <- mapM (\e -> value e >>= asVal) fields
    result <- emit TVal (OMake t v values)
    pure (result,TVal)
  Project i obj
    | LocalWord n (_,TProduct width) <- form env obj ->
        maybe (refuse "internal: projection outside the product result") pure
          (if i >= 0 && i < width then M.lookup (productField n i) env else Nothing)
    | Just width <- expressionWidth cx env obj -> do
        when (i < 0 || i >= width) (refuse "internal: projection outside the product result")
        fields <- lowerProduct cx env width obj
        pure (fields !! i,TVal)
    | otherwise -> do
        word <- value obj >>= asVal
        field <- emit TVal (OField i word)
        pure (field,TVal)
  TagTest _ _ x | LocalWord _ (_,TProduct _) <- form env x -> nullaryValue 1 1
  TagTest t v x -> value x >>= tagValue (cxPolicy cx) t v
  EqualLiteral x literal -> do
    lhs <- value x
    rhs <- value literal
    compareValues Eq lhs rhs
  Tick -> mapM_ emitDo (fuelTick (cxPolicy cx)) >> nullaryValue 0 0
  Lambda -> refuse "a lambda"
  Trap msg -> close (TUnreachable msg) >> throwError ()
  Binding n a b -> bindExpression cx env n a >>= \env' -> emitValue cx env' b
  Branch c t f -> condition cx env c >>= \p -> branchValue p (value t) (value f)
  Apply hd args -> applicationValue cx env hd args
  where value = emitValue cx env

applicationValue :: Cx -> Env -> Expression -> [Expression] -> L (VId,Ty)
applicationValue cx env headExpr arguments = case form env headExpr of
    GlobalName h
      | Just fused <- fusedSend cx env h arguments -> emitValue cx env fused
      | h == "$reuse.fresh", [obj,cell] <- arguments, LocalWord _ root <- form env obj,
        Construct tid variant fs@(_ : _) <- form env cell -> do
          fields <- mapM (\e -> value e >>= asVal) fs
          r <- asVal root
          v <- emit TVal (OReuse tid variant r fields)
          pure (v,TVal)
      | workerPrefix `isPrefixOf` h, M.notMember h (cxSigs cx) ->
          refuse ("call to scalar worker `" ++ h ++ "` without representation metadata")
      | Just (pts, _) <- M.lookup h (cxSigs cx), length pts /= length arguments ->
          refuse ("call to scalar worker `" ++ h ++ "` whose representation metadata has the wrong arity")
      | Just access<-vectorAccessOf cx env h arguments->snd <$> lowerVector cx env access
      | Just (callee, index, cell, stored) <- nodeAccess cx env h arguments -> lowerNode cx env callee index cell stored
      | Just (op,callee)<-scalarVectorCall cx env h (length arguments)->do
          values<-mapM (\arg->value arg >>= asVal) arguments
          case ScalarVector.planRead (cxPolicy cx) op callee values of
            Just plan->do
              let builder=vectorBuilder
              result<-ScalarVector.lowerRead builder plan
              pure (result,TVal)
            Nothing->(\result->(result,TVal)) <$> emit TVal (OCall callee values)
      -- exact Int arithmetic (fast tagged path, T_BIGINT slow path) and comparison
      | isPrim cx env h, Just o <- M.lookup h arithOps, [a,b] <- evaluated -> exactArithmetic o a b
      | isPrim cx env h, Just o <- M.lookup h cmpOps, [a,b] <- evaluated -> do
          lhs <- a
          rhs <- b
          compareValues o lhs rhs
      -- the bitwise primitives and the shifts: declared HAL names of arity
      -- two (band/bor/bxor/BITSHIFTL/BITSHIFTR). Proven-small TInt operands
      -- use the untagged one-instruction form; otherwise the tagged form
      -- whose slow path is fpr_g_<name>_call2 (exact T_BIGINT in bits.c).
      | isPrim cx env h, Just o <- M.lookup h bitOps, [a, b] <- arguments, Just (Prim 2 _ _) <- M.lookup h (cxHal cx) -> do
          ra <- value a
          rb <- value b
          case (snd ra, snd rb) of
            (TInt, TInt) -> do
              v <- emit TInt (OBit o (fst ra) (fst rb))
              pure (v, TInt)
            _ -> do
              x <- asVal ra
              y <- asVal rb
              v <- emit TVal (OBitVal o x y)
              pure (v, TVal)
      | isPrim cx env h, Just o <- M.lookup h shiftOps, [a, b] <- arguments, Just (Prim 2 (Just sym) _) <- M.lookup h (cxHal cx) -> do
          ra <- value a
          let width = policyWidth (cxPolicy cx)
          case (o, form env b) of
            -- to the right by a literal: the floor of the quotient by 2^k is
            -- the arithmetic shift, with no slow path once the value is a
            -- small Int; a raw operand stays raw
            -- to the left by a literal: the exact product by the constant
            -- 2^k, which the range pass and the raw-Int copies read
            (Shl, IntegerWord k) | k >= 0, k <= toInteger (intBits width) - 2 -> exactArithmetic Mul (pure ra) (integerValue (cxPolicy cx) (2 ^ k))
            (Shr, IntegerWord k) | k >= 0, snd ra == TInt -> do
              v <- emit TInt (OSarImm (fst ra) (fromInteger (min k (toInteger (widthBits width) - 1))))
              pure (v, TInt)
            (Shr, IntegerWord k) | k >= 0 -> do
              x <- asVal ra
              y <- value b >>= asVal
              v <- shiftRightBy width (fromInteger (min k (toInteger (widthBits width) - 1))) (Callee h (Foreign sym) [TVal, TVal] TVal) x y
              pure (v, TVal)
            _ -> do
              x <- asVal ra
              y <- value b >>= asVal
              v <- exactShift width o (Callee h (Foreign sym) [TVal, TVal] TVal) x y
              pure (v, TVal)
      -- F64 + - * / and comparisons on the 64-bit word: inline
      -- (floatBinOps/floatCmpOps);
      -- the values stay IEEE bits in TVal, nothing new crosses a call
      -- an F64 literal: its bits (Core.Syntax.floatLitBits), instead of a
      -- runtime f64frombits call
      | isPrim cx env h, policyWidth (cxPolicy cx) == W32,
        h == "f64frombits", [IntegerWord hi, IntegerWord lo] <- shapes -> boxedFloat W64 (hi*4294967296 + lo `mod` 4294967296)
      | isPrim cx env h, policyWidth (cxPolicy cx) == W32,
        h == "f32frombits", [IntegerWord bits] <- shapes -> boxedFloat W32 bits
      | isPrim cx env h, h == "f64frombits", polFloatInline (cxPolicy cx), policyWidth (cxPolicy cx) == W64,
        [IntegerWord hi, IntegerWord lo] <- shapes -> do
          let bits = ((hi * 4294967296) + (lo `mod` 4294967296)) `mod` (2 ^ (64 :: Int))
              signed = if bits >= 2 ^ (63 :: Int) then bits - 2 ^ (64 :: Int) else bits
          v <- emit TVal (OBits signed)
          pure (v, TVal)
      | isPrim cx env h, polFloatInline (cxPolicy cx), policyWidth (cxPolicy cx) == W64,
        Just o <- M.lookup h floatBinOps, [a, b] <- arguments -> do
          x <- value a >>= asVal
          y <- value b >>= asVal
          v <- emit TVal (OFloatBin o x y)
          pure (v, TVal)
      -- C6 stage 3c: an I64 constructor field's bits. Reading one boxes them
      -- as the cell the runtime's vu64 builds (fpr_num64_t: T_BITS variant 4,
      -- width 64, the bits), but inline: the constructor path's bump, not a
      -- call into I64.ofField and fpr_alloc. Storing one loads the bits out of
      -- the box (u64), not a call into I64.toField.
      | isPrim cx env h, h == "I64.ofField", policyWidth (cxPolicy cx) == W64, [a] <- arguments -> do
          bits <- value a >>= asVal
          width <- emit TVal (OBits 64)
          v <- emit TVal (OMake i64BoxTid i64BoxVariant [width, bits])
          pure (v, TVal)
      -- I64 operators on the raw words (C6 stage 3d): each operand's bits
      -- come out of its box (a load; Simplify.foldConversions forwards the
      -- bits of a box made in the same function, so a field read or the
      -- previous operation builds nothing), one wrapping instruction, and the
      -- answer is boxed again the same inline way (comparisons answer a
      -- predicate).  Division and remainder keep their C entries, with their
      -- zero-divisor and INT64_MIN / -1 rules.
      | isPrim cx env h, policyWidth (cxPolicy cx) == W64, Just o <- M.lookup h i64ArithOps, [a, b] <- arguments -> do
          x <- value a >>= asVal >>= i64Bits
          y <- value b >>= asVal >>= i64Bits
          r <- emit TVal (OI64Arith o x y)
          v <- i64Box r
          pure (v, TVal)
      | isPrim cx env h, policyWidth (cxPolicy cx) == W64, Just o <- M.lookup h i64BitOps, [a, b] <- arguments -> do
          x <- value a >>= asVal >>= i64Bits
          y <- value b >>= asVal >>= i64Bits
          r <- emit TVal (OI64Bit o x y)
          v <- i64Box r
          pure (v, TVal)
      | isPrim cx env h, policyWidth (cxPolicy cx) == W64, Just o <- M.lookup h i64CmpOps, [a, b] <- arguments -> do
          x <- value a >>= asVal >>= i64Bits
          y <- value b >>= asVal >>= i64Bits
          p <- emit TPred (OI64Cmp o x y)
          pure (p, TPred)
      | isPrim cx env h, h == "I64.toField", policyWidth (cxPolicy cx) == W64, [a] <- arguments -> do
          box <- value a >>= asVal
          addr <- emit TAddr (OAddress box)
          v <- emit TVal (OLoad TVal addr 16)
          pure (v, TVal)
      -- an Int as the nearest F64: inline when statically small TInt, runtime call for TVal (may be T_BIGINT)
      | isPrim cx env h, polFloatInline (cxPolicy cx), policyWidth (cxPolicy cx) == W64,
        h == "F64.ofInt", [a] <- arguments -> do
          r <- value a
          case r of
            (x, TInt) -> (\v -> (v, TVal)) <$> emit TVal (OFloatOfInt x)
            _ -> do
              v <- asVal r
              let c = Callee h (Foreign "fpr_prim_fn_F64_x2eofInt") [TVal] TVal
              (\res -> (res, TVal)) <$> emit TVal (OCall c [v])
      -- the square root is one instruction, correctly rounded like the C entry's
      | isPrim cx env h, polFloatInline (cxPolicy cx), policyWidth (cxPolicy cx) == W64,
        h == "F64.sqrt" || h == "F32.sqrt", [a] <- arguments -> do
          x <- value a >>= asVal
          v <- emit TVal ((if h == "F64.sqrt" then OFloatBin else OFloat32Bin) FSqrt x x)
          pure (v, TVal)
      | isPrim cx env h, polFloatInline (cxPolicy cx), policyWidth (cxPolicy cx) == W64,
        Just o <- M.lookup h floatCmpOps, [a, b] <- arguments -> do
          x <- value a >>= asVal
          y <- value b >>= asVal
          p <- emit TPred (OFloatCmp o x y)
          pure (p, TPred)
      -- an F32 literal is its 32 bits in the word (Codegen.floatLitBits: `li` of the bits)
      | isPrim cx env h, h == "f32frombits", polFloatInline (cxPolicy cx), policyWidth (cxPolicy cx) == W64,
        [IntegerWord b] <- shapes -> do
          v <- emit TVal (OBits (b `mod` (2 ^ (32 :: Int))))
          pure (v, TVal)
      | isPrim cx env h, polFloatInline (cxPolicy cx), policyWidth (cxPolicy cx) == W64,
        Just o <- M.lookup h float32BinOps, [a, b] <- arguments -> do
          x <- value a >>= asVal
          y <- value b >>= asVal
          v <- emit TVal (OFloat32Bin o x y)
          pure (v, TVal)
      | isPrim cx env h, polFloatInline (cxPolicy cx), policyWidth (cxPolicy cx) == W64,
        Just o <- M.lookup h float32CmpOps, [a, b] <- arguments -> do
          x <- value a >>= asVal
          y <- value b >>= asVal
          p <- emit TPred (OFloat32Cmp o x y)
          pure (p, TPred)
      | isPrim cx env h, h == "strlen", [a] <- arguments, Just (Prim 1 (Just sym) _) <- M.lookup h (cxHal cx) -> do
          str <- value a >>= asVal
          -- strlen is refused by calleeOf (it is in foreignName's inlined
          -- list): the convention comes from the HAL declaration directly.
          let c = Callee h (Foreign sym) [TVal] TVal
          case StringRead.planLength (cxPolicy cx) c str of
            Just plan -> do
              let builder = vectorBuilder
              result <- StringRead.lowerRead builder plan
              pure (result, TInt)
            Nothing -> do
              v <- emit TInt (OStrLen str)
              pure (v, TInt)
      | isPrim cx env h, h == "charAt", [a, b] <- arguments, Just (Prim 2 (Just sym) _) <- M.lookup h (cxHal cx) -> do
          str <- value a >>= asVal
          index <- value b >>= asInt
          let c = Callee h (Foreign sym) [TVal, TVal] TVal
          case StringRead.planElement (cxPolicy cx) c str index of
            Just plan -> do
              let builder = vectorBuilder
              result <- StringRead.lowerRead builder plan
              pure (result, TInt)
            Nothing -> do
              v <- emit TInt (OCharAt str index)
              pure (v, TInt)
      -- Deprecated compatibility primitives: fixed at the old 64-bit small-Int
      -- bounds on W64 (2^62 - 1 / -2^62) and W32 bounds on W32 so frozen pins
      -- continue to compile; refused in newly committed modules (Commit.hs).
      | isPrim cx env h, h `elem` ["intMin", "intMax"], [a] <- arguments, Just (Prim 1 _ _) <- M.lookup h (cxHal cx) -> do
          _ <- value a
          let (lo, hi) = intBounds (policyWidth (cxPolicy cx))
          v <- emit TInt (OConstInt (if h == "intMin" then lo else hi))
          pure (v, TInt)
      -- the raw forms of the scalar workers
      | isPrim cx env h, h == scalarPrefix ++ "unbox", [a] <- arguments -> value a >>= asInt >>= \v -> pure (v, TInt)
      | isPrim cx env h, h == scalarPrefix ++ "box", [a] <- arguments -> value a >>= asVal >>= \v -> pure (v, TVal)
      | isPrim cx env h, h == scalarPrefix ++ "isInt", [a] <- arguments -> do
          x <- value a >>= asVal
          p <- emit TPred (OIsInt x)
          pure (p, TPred)
      | isPrim cx env h, scalarPrefix `isPrefixOf` h, Just o <- M.lookup (drop (length scalarPrefix) h) arithOps, [a, b] <- arguments -> arith o a b
      | isPrim cx env h, scalarPrefix `isPrefixOf` h, Just o <- M.lookup (drop (length scalarPrefix) h) cmpOps, [a, b] <- arguments -> compare' o a b
      -- an inlined callee's entry safepoint (Inline.hs); its value is Unit
      | h == entryTickName, [_] <- arguments -> mapM_ emitDo (fuelTick (cxPolicy cx)) >> nullaryValue 0 0
      -- TRMC tail link store (Core.Typed.Trmc): overwrite field 1 of a uniquely owned Cons cell
      | h == "$trmc.setTail", [obj, val] <- arguments, M.notMember h env -> do
          o <- value obj >>= asVal
          v <- value val >>= asVal
          emitDo (OSetField 1 o v)
          nullaryValue 0 0
      -- a loop region's mark and back-edge test (docs/2026-10-25-REGIONS-LOOPS-CALLS.md):
      -- the hart's allocation clock is one hart-cell load; the test is a mask,
      -- a subtraction that cannot overflow (both sides lie in [0, mask]) and a
      -- compare against the region's slab.  No call: a hot loop pays three
      -- or four instructions an iteration.  runtime.c REGION_MASK and
      -- FPR_REGION_SLAB are the same numbers.
      | h == "$regionMark", [_] <- arguments, M.notMember h env -> do
          now <- regionClock cx
          pure (now, TInt)
      | h == "$regionRoom", [m] <- arguments, M.notMember h env -> do
          mark <- value m >>= asVal -- tagged: the target untags it in the test
          p <- emit TPred (ORegionRoom mark)
          pure (p, TPred)
      -- a saturated known call
      | M.notMember h env, Just c <- calleeOf cx h (length arguments) -> callValueWith c (sequence evaluated)
      -- a partial or over-saturated application of a known function: the
      -- whole spine is staged for one fpr_applyN
      | M.member h (cxProg cx) || M.member h (cxExt cx) -> lowerGlobal cx h >>= flip applyValue evaluated
      -- HAL declarations may deliberately hide the runtime arity (QOS uses
      -- a -> b for Sys.storeReq/bindStore). A partial or over-saturated
      -- primitive therefore applies its actual PAP rather than guessing a
      -- direct _call<n> entry.
      | Just (Prim ar _ (Just _)) <- M.lookup h (cxHal cx),
        ar <= arityCeiling, length arguments <= arityCeiling ->
          lowerGlobal cx h >>= flip applyValue evaluated
      | otherwise -> refuse ("the primitive `" ++ h ++ "`")
    -- a computed head (a branch, a let, an application answering a function)
    _ -> emitValue cx env headExpr >>= flip applyValue evaluated
  where
    value = emitValue cx env
    shapes = map (form env) arguments
    evaluated = map (emitValue cx env) arguments
    boxedFloat width bits = (\x -> (x,TVal)) <$> emit TVal (OBoxedFloat width (bits `mod` (2 ^ widthBits width)))
    arith o a b = do
      x <- value a >>= asInt
      y <- value b >>= asInt
      v <- emit TInt (OArith o x y)
      pure (v, TInt)
    compare' o a b = do
      ra <- value a
      rb <- value b
      compareValues o ra rb
