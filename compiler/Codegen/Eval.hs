{-# LANGUAGE LambdaCase, FlexibleContexts #-}
-- Codegen.Eval: the reference evaluator of the typed IR.
--
-- It states the semantics the backends must preserve: the result, the
-- trap (its text is the runtime primitive's, runtime/runtime.c) and the
-- order of effects, recorded as events.  It is not fast and it models no
-- machine: values are semantic (an Int is an Integer, an object is its
-- typeid, variant and fields), fuel is counted and never runs out, the
-- stack never fills.  Anything it cannot evaluate is `Stuck`, which is
-- a coverage gap or a compiler bug, never a program behaviour.
module Codegen.Eval
  ( RV (..), Event (..), Failure (..), Outcome (..), evalProgram, evalProgramWidth, rvBool, rvUnit
  , SolVal (..), SolMem, SolFallback (..), SolOutcome (..)
  , solFuelOverflow, solFuelPoison, solFuelTrap, solClassifyFuel, evalSolProgram
  ) where

import Codegen.IR
import Codegen.Target.Common (utf8Bytes)
import Control.Monad (foldM, when, unless, replicateM_)
import Data.Bits (shiftL, shiftR, xor, (.&.), (.|.))
import Data.Int (Int64)
import Data.Word (Word64)
import GHC.Float (castWord64ToDouble, castDoubleToWord64, double2Float, float2Double)
import Control.Monad.Except
import Control.Monad.State.Strict
import qualified Data.Map.Strict as M

-- a runtime value: a tagged Int, an object, a partial application of a
-- program function (its static PAP when no argument is supplied), or an
-- immortal object known only by its symbol (a primitive's object, a HAL
-- contract): opaque, equal only to itself
data RV = RInt Integer | RObj Int Int [RV] | RPap Name [RV] | RString [Int] | RSym String deriving (Eq, Ord, Show)

rvBool :: Bool -> RV
rvBool b = RObj 1 (if b then 1 else 0) []

rvUnit :: RV
rvUnit = RObj 0 0 []

data Event
  = EvSafepoint Name
  | EvStackCheck Name
  | EvCall Name [Val]
  | EvAllocate Name Int Int [RV]
  | EvTrap String
  deriving (Eq, Show)

data Failure = Trap String | Stuck String deriving (Eq, Show)

data Outcome = Outcome {ocResult :: Either Failure RV, ocEvents :: [Event]} deriving (Eq, Show)

data Val = VVal RV | VInt Integer | VPred Bool | VAddr RV Integer | VProduct [Val] deriving (Eq, Ord, Show)

type E = ExceptT Failure (State [Event])

event :: Event -> E ()
event e = lift (modify (e :))

stuck :: String -> E a
stuck = throwError . Stuck

trap :: String -> E a
trap msg = event (EvTrap msg) >> throwError (Trap msg)

evalProgram :: Program -> Name -> [RV] -> Outcome
evalProgram = evalProgramWidth W64

evalProgramWidth :: Width -> Program -> Name -> [RV] -> Outcome
evalProgramWidth width program name args =
  let (r, evs) = runState (runExceptT (callFn width program name (map VVal args))) []
   in Outcome (fmap (\case VVal v -> v; VInt n -> RInt n; VPred b -> rvBool b; VAddr {} -> RSym "<address>"; VProduct {} -> RSym "<product>") r) (reverse evs)

callFn :: Width -> Program -> Name -> [Val] -> E Val
callFn width program name args = do
  fn <- maybe (stuck ("call to " ++ name ++ ", which is not in the lowered program")) pure (M.lookup name program)
  event (EvCall name args)
  let blocks = M.fromList [(bId b, b) | b <- fnBlocks fn]
      -- a block sees every value its dominators defined (the verifier's
      -- dominance check is what makes carrying the whole environment sound)
      run bid ins outer = do
        b <- maybe (stuck ("no block " ++ show bid)) pure (M.lookup bid blocks)
        when (length ins /= length (bParams b)) (stuck ("block " ++ show bid ++ ": argument count"))
        env <- foldM instr (M.union (M.fromList (zip (map fst (bParams b)) ins)) outer) (bInstrs b)
        case bTerm b of
          TRet v -> look env v
          TRetProduct vs -> VProduct <$> mapM (look env) vs
          TBr t as -> mapM (look env) as >>= \as' -> run t as' env
          TCondBr c t as e bs -> do
            p <- look env c >>= \case VPred p -> pure p; x -> stuck ("condbr on " ++ show x)
            if p then mapM (look env) as >>= \as' -> run t as' env else mapM (look env) bs >>= \bs' -> run e bs' env
          TTailCall c as -> do
            when (isForeign c) (stuck ("a foreign tail call to " ++ calleeName c ++ ": the evaluator models no C"))
            case calleeKind c of Generated s -> stuck ("a tail call of the vector kernel " ++ s ++ ": the evaluator models no kernel"); _ -> pure ()
            mapM (look env) as >>= callFn width program (calleeName c)
          TUnreachable msg -> trap msg
      -- Private result slots cannot collide with verified SSA identities.
      resultSlot i = VId (-i)
      instr env (Instr (Just (v, _)) (OCallProduct c as)) = do
        args' <- mapM (look env) as
        when (isForeign c) (stuck ("a foreign call to " ++ calleeName c ++ ": the evaluator models no C"))
        callFn width program (calleeName c) args' >>= \case
          VProduct (a:bs) -> pure (M.union (M.fromList (zip (map resultSlot [1..]) bs)) (M.insert v a env))
          x -> stuck ("a product call answered " ++ show x)
      instr env (Instr (Just (v, _)) (OResult i)) =
        maybe (stuck "a product word without a product call") (\x -> pure (M.insert v x (M.delete (resultSlot i) env))) (M.lookup (resultSlot i) env)
      instr env (Instr Nothing (OSetField n objV valV)) = do
        target <- val env objV
        newField <- val env valV
        updated <- case target of
          RObj t c fs | n >= 0 && n < length fs ->
            pure (RObj t c (take n fs ++ [newField] ++ drop (n + 1) fs))
          _ -> stuck "a field store outside its statically typed constructor"
        let replace r
              | r == target = updated
              | RObj t c fs <- r = RObj t c (map replace fs)
              | otherwise = r
            updateSlot k v
              | k == valV = v
              | VVal r <- v = VVal (replace r)
              | otherwise = v
        pure (M.mapWithKey updateSlot env)
      instr env (Instr d op) = do
        r <- opValue env op
        case (d, r) of
          (Just (v, _), Just x) -> pure (M.insert v x env)
          (Nothing, Nothing) -> pure env
          _ -> stuck "an instruction's definition disagrees with its operation"
      opValue env = \case
        OAddress v -> val env v >>= \case
          -- the managed String layout (W64 str_t, runtime/fpr.h), the one
          -- address the inline read fragments (Codegen.StringRead) form
          r@RString {} -> pure (Just (VAddr r 0))
          _ -> stuck "unmanaged memory is outside the Core evaluator; use the native kernel oracle"
        OVectorView _ _ -> stuck "unmanaged memory is outside the Core evaluator"
        OIndex _ _ -> stuck "unmanaged memory is outside the Core evaluator"
        OIndexByte a i -> look env a >>= \case
          VAddr r off -> do
            n <- int env i
            pure (Just (VAddr r (off + n)))
          _ -> stuck "a byte cursor outside managed String memory"
        OLoad TInt a off -> look env a >>= \case
          VAddr (RString bs) base | base + toInteger off == 8 -> pure (Just (VInt (toInteger (length bs))))
          _ -> stuck "unmanaged memory is outside the Core evaluator"
        OLoadByte a off -> look env a >>= \case
          VAddr (RString bs) base | let i = base + toInteger off - 16, i >= 0 && i < toInteger (length bs) ->
            pure (Just (VInt (toInteger (bs !! fromInteger i))))
          _ -> stuck "unmanaged memory is outside the Core evaluator"
        OLoad {} -> stuck "unmanaged memory is outside the Core evaluator"
        OStore _ _ _ _ -> stuck "unmanaged memory is outside the Core evaluator"
        OSetField {} -> stuck "internal: a field store with a result"
        OConstInt n -> pure (Just (VInt n))
        OHartCell _ -> pure (Just (VInt 0)) -- the evaluator allocates nothing: the clock never moves
        ORegionRoom _ -> pure (Just (VPred True))
        ONullary t v -> pure (Just (VVal (RObj t v [])))
        OString s -> pure (Just (VVal (RString (utf8Bytes s))))
        OMake tid variant fields -> do
          fs <- mapM (val env) fields
          event (EvAllocate (fnName fn) tid variant fs)
          pure (Just (VVal (RObj tid variant fs)))
        -- value semantics: the reused object is the new value (the old one
        -- is consumed; no program can observe the difference)
        OReuse tid variant root fields -> do
          _ <- val env root
          fs <- mapM (val env) fields
          pure (Just (VVal (RObj tid variant fs)))
        OField n obj -> val env obj >>= \case
          RObj _ _ fs | n >= 0 && n < length fs -> pure (Just (VVal (fs !! n)))
          _ -> stuck "a field projection outside its statically typed constructor"
        OStrLen str -> do
          bs <- string env "String.len" str
          pure (Just (VInt (toInteger (length bs))))
        OCharAt str index -> do
          bs <- string env "String.at" str
          n <- int env index
          when (n < 0 || n >= toInteger (length bs))
            (trap ("precondition violated: String.at requires (i >= 0 and i < " ++ show (length bs) ++ "), got i=" ++ show n))
          pure (Just (VInt (toInteger (bs !! fromInteger n))))
        OTag v -> int env v >>= \n -> pure (Just (VVal (RInt n)))
        OUntag v -> val env v >>= \case
          RInt n -> pure (Just (VInt n))
          x -> stuck ("untag of an object " ++ show x)
        -- the evaluator has no words: the field holds the integer
        OWordOfInt v -> int env v >>= \n -> pure (Just (VVal (RInt n)))
        OIntOfWord lo hi v -> val env v >>= \case
          RInt n | n >= lo && n <= hi -> pure (Just (VInt n))
          x -> stuck ("a raw field outside its range " ++ show lo ++ ".." ++ show hi ++ ": " ++ show x)
        OBoolOf v -> predicate env v >>= \b -> pure (Just (VVal (rvBool b)))
        OTruth v -> val env v >>= \case
          RObj 1 b [] -> pure (Just (VPred (b /= 0)))
          x -> stuck ("truth of " ++ show x)
        ONot v -> predicate env v >>= \b -> pure (Just (VPred (not b)))
        OIsInt v -> val env v >>= \case
          RInt _ -> pure (Just (VPred True))
          _ -> pure (Just (VPred False))
        OTagTest t c v -> val env v >>= \case
          RObj t' c' _ -> pure (Just (VPred (t == t' && c == c')))
          RInt _ -> pure (Just (VPred False))
          RSym s -> stuck ("a tag test on the immortal object " ++ s ++ ", whose typeid the evaluator does not model")
          RString _ -> pure (Just (VPred (t == 9000 && c == 0)))
          RPap _ _ -> pure (Just (VPred False)) -- T_PAP is no constructor's typeid
        OVariantTest t c v -> val env v >>= \case
          RObj t' c' _ -> pure (Just (VPred (t == t' && c == c')))
          RInt _ -> pure (Just (VPred False))
          RSym s -> stuck ("a variant test on the immortal object " ++ s ++ ", whose typeid the evaluator does not model")
          RString _ -> pure (Just (VPred False))
          RPap _ _ -> pure (Just (VPred False))
        OVariantOf t v -> val env v >>= \case
          RObj t' c' _ | t == t' -> pure (Just (VInt (fromIntegral c')))
          RObj {} -> pure (Just (VInt (-1)))
          RInt _ -> pure (Just (VInt (-1)))
          RSym s -> stuck ("a variant read on the immortal object " ++ s ++ ", whose typeid the evaluator does not model")
          RString _ -> pure (Just (VInt (if t == 9000 then 0 else -1)))
          RPap _ _ -> pure (Just (VInt (-1)))
        OSymbol sym -> pure (Just (VVal (RSym sym)))
        OFunValue n -> pure (Just (VVal (RPap n [])))
        OApply f as -> do
          h <- val env f
          args' <- mapM (val env) as
          r <- applyN width program h args'
          pure (Just (VVal r))
        OKernelArith o a b -> do
          x <- int env a
          y <- int env b
          when (o == Div && y == 0) (trap "division by zero")
          -- floored, as runtime/runtime.c and the native floorDiv paths state (D8)
          let result = case o of Add -> x+y; Sub -> x-y; Mul -> x*y; Div -> x `div` y
          unless (intFitsWidth width result) (trap ("Int overflow in a vector kernel: the result does not fit an Int (" ++ show (fst (intBounds width)) ++ ".." ++ show (snd (intBounds width)) ++ "); I64 is the type that wraps"))
          pure (Just (VInt result))
        OArith o a b -> do
          x <- int env a
          y <- int env b
          r <- arith width o x y
          pure (Just (VInt r))
        OArithVal o a b -> do
          x <- val env a >>= \case RInt n -> pure n; v -> stuck ("an Int was needed, found " ++ show v)
          y <- val env b >>= \case RInt n -> pure n; v -> stuck ("an Int was needed, found " ++ show v)
          when (o == Div && y == 0) (trap "division by zero")
          let r = case o of Add -> x + y; Sub -> x - y; Mul -> x * y; Div -> x `div` y
          pure (Just (VVal (RInt r)))
        OSmallWord v -> Just . VPred . intFitsWidth width <$> int env v
        OArithFits o a b -> do
          x <- int env a
          y <- int env b
          let r = case o of Add -> Just (x + y); Sub -> Just (x - y); Mul -> Just (x * y); Div -> if y == 0 then Nothing else Just (x `div` y)
          pure (Just (VPred (maybe False (intFitsWidth width) r)))
        -- proven not to trap (Codegen.Interval, Simplify.foldDivisors); the
        -- evaluator still checks a zero divisor, so a wrong proof shows as a
        -- trap here. Add/Sub/Mul and a minInt / -1 overflow are returned as
        -- unbounded Integers (the reference RawInts/Eval contract): a fit
        -- trap would disagree with copies that take this op past the small
        -- range on a proven-safe path's shadow.
        OArithU o a b -> do
          x <- int env a
          y <- int env b
          when (o == Div && y == 0) (trap "division by zero")
          pure (Just (VInt (case o of Add -> x+y; Sub -> x-y; Mul -> x*y; Div -> x `div` y)))
        OShlImm a k -> do
          x <- int env a
          pure (Just (VInt (x * 2 ^ k)))
        OSarImm a k -> do
          x <- int env a
          pure (Just (VInt (x `div` 2 ^ k)))
        OBit o a b -> do
          x <- int env a
          y <- int env b
          pure (Just (VInt (bit o x y)))
        -- exact Int band/bor/bxor (fast tagged path, T_BIGINT slow path):
        -- two's-complement infinite, like Haskell Bits Integer
        OBitVal o a b -> do
          x <- val env a >>= \case RInt n -> pure n; v -> stuck ("an Int was needed, found " ++ show v)
          y <- val env b >>= \case RInt n -> pure n; v -> stuck ("an Int was needed, found " ++ show v)
          pure (Just (VVal (RInt (bit o x y))))
        OShift o a b -> do
          x <- int env a
          n <- int env b
          r <- shift width o x n
          pure (Just (VInt r))
        OCmp o a b -> do
          x <- int env a
          y <- int env b
          pure (Just (VPred (cmp o x y)))
        OCmpVal o a b -> do
          x <- val env a >>= \case RInt n -> pure n; v -> stuck ("an Int was needed, found " ++ show v)
          y <- val env b >>= \case RInt n -> pure n; v -> stuck ("an Int was needed, found " ++ show v)
          pure (Just (VPred (cmp o x y)))
        OEqVal eq a b -> do
          x <- val env a
          y <- val env b
          pure (Just (VPred ((x == y) == eq)))
        OBits _ -> stuck "a raw-bits constant (an F64 literal): the evaluator models no floats"
        OBoxedFloat _ _ -> stuck "a boxed float constant: the evaluator models no floats"
        OBigInt n -> pure (Just (VVal (RInt n)))
        OFloatBin _ _ _ -> stuck "an inline F64 operation: the evaluator models no floats (F64 values come from C entries it does not model either)"
        OFloatOfInt _ -> stuck "an inline Int to F64 conversion: the evaluator models no floats"
        OI64Arith _ _ _ -> stuck "an inline I64 operation: the evaluator models no I64 boxes (their bits come from C entries it does not model either)"
        OI64Bit _ _ _ -> stuck "an inline I64 bit operation: the evaluator models no I64 boxes"
        OI64Cmp _ _ _ -> stuck "an inline I64 comparison: the evaluator models no I64 boxes"
        OFloatCmp _ _ _ -> stuck "an inline F64 comparison: the evaluator models no floats"
        OFloatCmpTree {} -> stuck "a comparison tree: the evaluator models no floats"
        OFloat32CmpTree {} -> stuck "a comparison tree: the evaluator models no floats"
        OFloat32Tree _ -> stuck "an F32 tree: the evaluator models no floats"
        OFloatTree _ -> stuck "a float tree: the evaluator models no floats"
        OFloat32Bin _ _ _ -> stuck "an inline F32 operation: the evaluator models no floats"
        OFloat32Cmp _ _ _ -> stuck "an inline F32 comparison: the evaluator models no floats"
        OCall c as -> do
          args' <- mapM (look env) as
          case stringEntry c args' of
            Just r -> r
            Nothing -> do
              when (isForeign c) (stuck ("a foreign call to " ++ calleeName c ++ ": the evaluator models no C"))
              case calleeKind c of Generated s -> stuck ("a call of the vector kernel " ++ s ++ ": the evaluator models no kernel"); _ -> pure ()
              r <- callFn width program (calleeName c) args'
              pure (Just r)
        OCallProduct _ _ -> stuck "internal: a product call outside its definition"
        OResult _ -> stuck "internal: a product word outside its definition"
        OSafepoint -> event (EvSafepoint (fnName fn)) >> pure Nothing
        OSafepointN n -> replicateM_ n (event (EvSafepoint (fnName fn))) >> pure Nothing
        OSimdPair {} -> stuck "a NEON pair over unmanaged memory is outside the Core evaluator"
        ORvvVlMax -> stuck "the vector length is a machine fact outside the Core evaluator"
        ORvvLanes _ _ -> stuck "vector lanes over unmanaged memory are outside the Core evaluator"
        ORvvSumLoaded _ -> stuck "vector lanes over unmanaged memory are outside the Core evaluator"
        OStackCheck -> event (EvStackCheck (fnName fn)) >> pure Nothing
        op | isSolJitOp op -> stuck "SolJitIR operation is outside the NativeIR evaluator; use evalSolProgram"
      look env v = maybe (stuck ("no value " ++ show v)) pure (M.lookup v env)
      int env v = look env v >>= \case VInt n -> pure n; x -> stuck ("an Int was needed, found " ++ show x)
      val env v = look env v >>= \case VVal x -> pure x; x -> stuck ("a runtime value was needed, found " ++ show x)
      string env prim v = val env v >>= \case RString bs -> pure bs; _ -> trap (prim ++ ": not a string")
      -- the string C entries the inline read fragments (Codegen.StringRead)
      -- fall back to on a guard miss, with the runtime's checks in their
      -- order and their exact trap texts (runtime/runtime.c g_charAt/g_strlen)
      stringEntry c args' = case (calleeKind c, args') of
        (Foreign "fpr_g_strlen_call1", [VVal s]) -> Just $ case s of
          RString bs -> pure (Just (VVal (RInt (toInteger (length bs)))))
          _ -> trap "String.len: not a string"
        (Foreign "fpr_g_charAt_call2", [VVal s, VVal (RInt n)]) -> Just $ case s of
          RString bs -> do
            when (n < 0 || n >= toInteger (length bs))
              (trap ("precondition violated: String.at requires (i >= 0 and i < " ++ show (length bs) ++ "), got i=" ++ show n))
            pure (Just (VVal (RInt (toInteger (bs !! fromInteger n)))))
          _ -> trap "String.at: not a string"
        (Foreign "fpr_g_BITSHIFTL_call2", [VVal (RInt x), VVal (RInt n)]) -> Just (Just . VVal . RInt <$> exactShiftInt Shl x n)
        (Foreign "fpr_g_BITSHIFTR_call2", [VVal (RInt x), VVal (RInt n)]) -> Just (Just . VVal . RInt <$> exactShiftInt Shr x n)
        _ -> Nothing
      predicate env v = look env v >>= \case VPred b -> pure b; x -> stuck ("a predicate was needed, found " ++ show x)
  run (fnEntry fn) args M.empty

-- the generic application as runtime/runtime.c fpr_applyN states it: an
-- Int or an object that is no PAP traps by name; fewer arguments than the
-- function still needs make a larger PAP; exactly enough call it; more
-- call it with what it needs and apply the result to the rest
applyN :: Width -> Program -> RV -> [RV] -> E RV
applyN width program f args = case f of
  RInt _ -> trap "apply: applied an integer"
  RObj _ _ _ -> trap "apply: not a function value"
  RString _ -> trap "apply: not a function value"
  RSym s -> stuck ("an application of the immortal object " ++ s ++ ": the evaluator models no C")
  RPap n supplied -> do
    fn <- maybe (stuck ("an application of " ++ n ++ ", which is not in the lowered program")) pure (M.lookup n program)
    let arity = length (fnSourceParams fn)
        need = arity - length supplied
    if length args < need
      then pure (RPap n (supplied ++ args))
      else do
        r <- callFn width program n (map VVal (supplied ++ take need args))
        let rest = drop need args
        r' <- case r of VVal v -> pure v; VInt k -> pure (RInt k); VPred b -> pure (rvBool b)
        if null rest then pure r' else applyN width program r' rest

-- Int + - * / as runtime/runtime.c states them: the result must fit the
-- Int range; / refuses a zero divisor first; division is floored (D8).
arith :: Width -> ArithOp -> Integer -> Integer -> E Integer
arith width o x y = case o of
  Add -> fit (x + y)
  Sub -> fit (x - y)
  Mul -> fit (x * y)
  Div
    | y == 0 -> trap "division by zero"
    | otherwise -> fit (x `div` y)
  where
    fit r
      | intFitsWidth width r = pure r
      | otherwise =
          trap ("Int overflow: " ++ show x ++ " " ++ arithSymbol o ++ " " ++ show y
                  ++ " does not fit an Int (" ++ show (fst (intBounds width)) ++ ".." ++ show (snd (intBounds width)) ++ "); I64 is the type that wraps")

cmp :: CmpOp -> Integer -> Integer -> Bool
cmp = \case Lt -> (<); Gt -> (>); Le -> (<=); Ge -> (>=); Eq -> (==); Ne -> (/=)

-- band/bor/bxor on the untagged Ints (runtime/bits.c): two's complement,
-- bit for bit; the result of two 63-bit values is a 63-bit value
bit :: BitOp -> Integer -> Integer -> Integer
bit = \case BAnd -> (.&.); BOr -> (.|.); BXor -> xor

-- The machine shift (OShift): the 64-bit shift of the untagged value,
-- logical to the right, and the low 63 bits sign-extended. A count outside
-- the word is the C entry: exact, and a negative count traps with its text.
shift :: Width -> ShiftOp -> Integer -> Integer -> E Integer
shift width o x n
  | n < 0 || n >= toInteger (widthBits width) = exactShiftInt o x n
  | otherwise = pure $ case o of
      Shl -> wrapInt width (x `shiftL` fromInteger n)
      Shr -> wrapInt width ((x `mod` 2 ^ widthBits width) `shiftR` fromInteger n)

-- runtime/bigint.inc fpr_int_shl / fpr_int_shr: a * 2^n and floor (a / 2^n)
exactShiftInt :: ShiftOp -> Integer -> Integer -> E Integer
exactShiftInt o x n
  | n < 0 = trap (shiftName o ++ ": shift must not be negative")
  | otherwise = pure $ case o of
      Shl -> x * 2 ^ n
      Shr -> x `div` 2 ^ n

-- ===========================================================================
-- SolJitIR reference evaluator
-- ===========================================================================

data SolVal
  = SVRaw64 Int64
  | SVF64 Word64
  | SVPred Bool
  | SVAddr Int
  deriving (Eq, Ord, Show)

type SolMem = M.Map Int (M.Map Int64 Word64)

data SolFallback
  = SFNone
  | SFOverflow
  | SFDivZero
  | SFTrap
  | SFOutOfFuel
  deriving (Eq, Ord, Show)

data SolOutcome = SolOutcome
  { soResult :: Either String SolVal
  , soFuel :: Int64
  , soFallback :: SolFallback
  , soMem :: SolMem
  }
  deriving (Eq, Show)

solFuelOverflow, solFuelPoison, solFuelTrap :: Int64
solFuelOverflow = -2305843009213693952 -- -2^61
solFuelPoison   = -4611686018427387904 -- -2^62
solFuelTrap     = -6917529027641081856 -- -(2^62 + 2^61)

solClassifyFuel :: Int64 -> SolFallback
solClassifyFuel f
  | f <= solFuelTrap + 1152921504606846976     = SFTrap
  | f <= solFuelPoison + 1152921504606846976   = SFDivZero
  | f <= solFuelOverflow + 1152921504606846976 = SFOverflow
  | f < 0                                      = SFOutOfFuel
  | otherwise                                  = SFNone

data SolState = SolState
  { ssFuel :: !Int64
  , ssMem :: !SolMem
  }

type SolE = ExceptT String (State SolState)

poisonSolFuel :: Int64 -> SolE ()
poisonSolFuel p = lift $ modify $ \s ->
  if ssFuel s > solFuelOverflow then s { ssFuel = p } else s

tickSolFuel :: SolE ()
tickSolFuel = lift $ modify $ \s -> s { ssFuel = ssFuel s - 1 }

evalSolProgram :: Program -> Name -> [SolVal] -> Int64 -> SolMem -> SolOutcome
evalSolProgram program name args initFuel initMem =
  let (res, st) = runState (runExceptT (callSolFn program name args)) (SolState initFuel initMem)
   in SolOutcome res (ssFuel st) (solClassifyFuel (ssFuel st)) (ssMem st)

callSolFn :: Program -> Name -> [SolVal] -> SolE SolVal
callSolFn program name args = do
  fn <- maybe (throwError ("SolJitIR: missing function " ++ name)) pure (M.lookup name program)
  let blocks = M.fromList [(bId b, b) | b <- fnBlocks fn]
      run bid ins outer = do
        b <- maybe (throwError ("SolJitIR: missing block " ++ show bid)) pure (M.lookup bid blocks)
        when (length ins /= length (bParams b)) (throwError ("SolJitIR: block " ++ show bid ++ " arg count"))
        env <- foldM instr (M.union (M.fromList (zip (map fst (bParams b)) ins)) outer) (bInstrs b)
        case bTerm b of
          TRet v -> look env v
          TRetProduct _ -> throwError "SolJitIR: TRetProduct not allowed"
          TBr t as -> mapM (look env) as >>= \as' -> run t as' env
          TCondBr c t as e bs -> do
            p <- predV env c
            if p
              then mapM (look env) as >>= \as' -> run t as' env
              else mapM (look env) bs >>= \bs' -> run e bs' env
          TTailCall c as -> do
            unless (calleeKind c == Local) (throwError ("SolJitIR: non-Local tail call " ++ calleeName c))
            mapM (look env) as >>= callSolFn program (calleeName c)
          TUnreachable msg -> throwError ("SolJitIR: unreachable: " ++ msg)
      instr env (Instr d op) = do
        r <- opSol env op
        case (d, r) of
          (Just (v, _), Just x) -> pure (M.insert v x env)
          (Nothing, Nothing) -> pure env
          _ -> throwError "SolJitIR: instruction definition disagrees with operation"
      opSol env = \case
        OConstRaw64 n -> pure (Just (SVRaw64 n))
        OConstF64 w -> pure (Just (SVF64 w))
        OSolArith o a b -> do
          x <- raw64 env a
          y <- raw64 env b
          r <- solArithChecked o x y
          pure (Just (SVRaw64 r))
        OSolArithU o a b -> do
          x <- raw64 env a
          y <- raw64 env b
          r <- solArithUnchecked o x y
          pure (Just (SVRaw64 r))
        ORawCmp o a b -> do
          x <- raw64 env a
          y <- raw64 env b
          pure (Just (SVPred (solCmp o x y)))
        OF64Bin o a b -> do
          x <- f64 env a
          y <- f64 env b
          let r = case o of
                FAdd -> x + y
                FSub -> x - y
                FMul -> x * y
                FDiv -> x / y
                FSqrt -> sqrt x
          pure (Just (SVF64 (castDoubleToWord64 r)))
        OF64Unary o a -> do
          x <- f64 env a
          let r = case o of
                FUSqrt -> sqrt x
                FUFloor -> ieeeFloor x
                FURint -> ieeeRint x
                FURound32 -> float2Double (double2Float x)
          pure (Just (SVF64 (castDoubleToWord64 r)))
        OF64Cmp o a b -> do
          x <- f64 env a
          y <- f64 env b
          pure (Just (SVPred (solCmpF64 o x y)))
        OF64FromRaw64 a -> do
          x <- raw64 env a
          pure (Just (SVF64 (castDoubleToWord64 (fromIntegral x :: Double))))
        ORaw64FromF64 a -> do
          x <- f64 env a
          pure (Just (SVRaw64 (f64ToInt64Trunc x)))
        ORaw64OfPred a -> do
          p <- predV env a
          pure (Just (SVRaw64 (if p then 1 else 0)))
        OPredOfRaw64 a -> do
          x <- raw64 env a
          pure (Just (SVPred (x /= 0)))
        OLoadIdx t base idx -> do
          bid <- addr env base
          i <- raw64 env idx
          mem <- lift (gets ssMem)
          buf <- maybe (throwError ("SolJitIR: missing buffer " ++ show bid)) pure (M.lookup bid mem)
          w <- maybe (throwError ("SolJitIR: out-of-bounds read buf=" ++ show bid ++ " idx=" ++ show i)) pure (M.lookup i buf)
          pure $ Just $ case t of
            TRaw W64 -> SVRaw64 (fromIntegral w)
            TF64 -> SVF64 w
            TAddr -> SVAddr (fromIntegral w)
            _ -> SVRaw64 (fromIntegral w)
        OStoreIdx _ base idx valV -> do
          bid <- addr env base
          i <- raw64 env idx
          v <- look env valV
          w <- case v of
            SVRaw64 n -> pure (fromIntegral n)
            SVF64 bits -> pure bits
            SVAddr b2 -> pure (fromIntegral b2)
            SVPred p -> pure (if p then 1 else 0)
          lift $ modify $ \s ->
            let mem = ssMem s
                buf = M.findWithDefault M.empty bid mem
             in s { ssMem = M.insert bid (M.insert i w buf) mem }
          pure Nothing
        OSolFuelTick -> tickSolFuel >> pure Nothing
        OSolTrap -> poisonSolFuel solFuelTrap >> pure Nothing
        ONot a -> predV env a >>= \p -> pure (Just (SVPred (not p)))
        OCall c as -> do
          unless (calleeKind c == Local) (throwError ("SolJitIR: non-Local call " ++ calleeName c))
          args' <- mapM (look env) as
          r <- callSolFn program (calleeName c) args'
          pure (Just r)
        op -> throwError ("SolJitIR: unsupported operation " ++ show op)
      look env v = maybe (throwError ("SolJitIR: undefined " ++ show v)) pure (M.lookup v env)
      raw64 env v = look env v >>= \case SVRaw64 n -> pure n; x -> throwError ("SolJitIR: expected Raw64, got " ++ show x)
      f64 env v = look env v >>= \case SVF64 w -> pure (castWord64ToDouble w); x -> throwError ("SolJitIR: expected F64, got " ++ show x)
      predV env v = look env v >>= \case SVPred p -> pure p; x -> throwError ("SolJitIR: expected Pred, got " ++ show x)
      addr env v = look env v >>= \case SVAddr b -> pure b; x -> throwError ("SolJitIR: expected Addr, got " ++ show x)
  run (fnEntry fn) args M.empty

solArithChecked :: ArithOp -> Int64 -> Int64 -> SolE Int64
solArithChecked o x y = case o of
  Add -> check (toInteger x + toInteger y) (x + y)
  Sub -> check (toInteger x - toInteger y) (x - y)
  Mul -> check (toInteger x * toInteger y) (x * y)
  Div
    | y == 0 -> poisonSolFuel solFuelPoison >> pure 0
    | x == minBound && y == -1 -> poisonSolFuel solFuelOverflow >> pure minBound
    | otherwise -> pure (x `div` y)
  where
    lo = toInteger (minBound :: Int64)
    hi = toInteger (maxBound :: Int64)
    check exact wrapped
      | exact < lo || exact > hi = poisonSolFuel solFuelOverflow >> pure wrapped
      | otherwise = pure wrapped

solArithUnchecked :: ArithOp -> Int64 -> Int64 -> SolE Int64
solArithUnchecked o x y = case o of
  Add -> pure (x + y)
  Sub -> pure (x - y)
  Mul -> pure (x * y)
  Div
    | y == 0 -> throwError "SolJitIR: unchecked division by zero"
    | x == minBound && y == -1 -> throwError "SolJitIR: unchecked minBound / -1 overflow"
    | otherwise -> pure (x `div` y)

solCmp :: CmpOp -> Int64 -> Int64 -> Bool
solCmp = \case Lt -> (<); Gt -> (>); Le -> (<=); Ge -> (>=); Eq -> (==); Ne -> (/=)

solCmpF64 :: CmpOp -> Double -> Double -> Bool
solCmpF64 = \case Lt -> (<); Gt -> (>); Le -> (<=); Ge -> (>=); Eq -> (==); Ne -> (/=)

ieeeFloor :: Double -> Double
ieeeFloor d
  | isNaN d || isInfinite d || d == 0 = d
  | otherwise = fromIntegral (floor d :: Integer)

ieeeRint :: Double -> Double
ieeeRint d
  | isNaN d || isInfinite d || d == 0 = d
  | otherwise =
      let r = fromIntegral (round d :: Integer) :: Double
       in if r == 0 && d < 0 then negate 0.0 else r

f64ToInt64Trunc :: Double -> Int64
f64ToInt64Trunc d
  | isNaN d = 0
  | d >= 9223372036854775808.0 = maxBound
  | d < -9223372036854775808.0 = minBound
  | otherwise = truncate d
