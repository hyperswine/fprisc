{-# LANGUAGE LambdaCase #-}

-- Codegen.Target.Select — shared 64-bit native selection state, whole-function
-- facts, block entry validation, branch/move lowering, and bounds-token helpers
-- shared by Codegen.Target.A64 and Codegen.Target.X64.

module Codegen.Target.Select
  ( Sel (..),
    Se,
    refuse,
    emitI,
    emitL,
    freshV,
    freshL,
    vreg,
    blockLabel,
    any',
    fix,
    primSymbol,
    cmpSym,
    cmpCond,
    negateCmpOp,
    flipCmpOp,
    negateCond,
    headerFits,
    nullarySymbol,
    entryBlock,
    savedObjs,
    frameCeiling,
    SelectFacts (..),
    computeSelectFacts,
    runSelect,
    checkBlockEntry,
    parallelMovesWith,
    condBranchWith,
    boundsTokOf,
    isAsmInstruction,
  )
where

import Codegen.Bounds (Flow (..), Tok (..))
import Codegen.Frame (FrameKind (SavedRegister), FrameObj (..), FrameRef (..))
import Codegen.IR
import qualified Codegen.Opcode as O
import Codegen.Policy (Policy (..), Profile (..), StackPolicy (..), policyWidth, validatePolicy)
import qualified Codegen.Protocol as Protocol
import Codegen.Selected
import Codegen.Target.Common (BumpRefills, bumpRefill, mangleName)
import Control.Monad (forM_, unless, when)
import Control.Monad.State.Strict hiding (fix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- ---- selection state ---------------------------------------------------

data Sel = Sel
  { selNext :: Int, -- next virtual register
    selLabel :: Int,
    selItems :: [Item], -- reversed
    selManaged :: S.Set VReg, -- virtual registers that hold tagged words
    selNullaries :: S.Set (Int, Int),
    selStrings :: S.Set String, -- the string literals the function names
    selBigInts :: S.Set Integer -- the big-integer literals it names
  }

type Se = StateT Sel (Either String)

refuse :: String -> Se a
refuse = lift . Left

emitI :: SInstr -> Se ()
emitI i = modify (\s -> s {selItems = I i : selItems s})

emitL :: Label -> Se ()
emitL l = modify (\s -> s {selItems = ILabel l : selItems s})

freshV :: Bool -> Se VReg
freshV managed = do
  n <- gets selNext
  modify (\s -> s {selNext = n + 1, selManaged = if managed then S.insert (VReg n) (selManaged s) else selManaged s})
  pure (VReg n)

freshL :: String -> Se Label
freshL base = do
  n <- gets selLabel
  modify (\s -> s {selLabel = n + 1})
  pure (Label (base ++ show n))

vreg :: VId -> VReg
vreg (VId n) = VReg n

blockLabel :: BId -> Label
blockLabel (BId n) = Label ("b" ++ show n)

any' :: VReg -> Operand
any' v = OV v (Any GPR)

fix :: VReg -> Phys -> Operand
fix v p = OV v (Fix p)

-- ---- shared scalar/comparison/symbol helpers ---------------------------

primSymbol :: ArithOp -> String
primSymbol o = "fpr_prim_fn_" ++ mangleName (arithSymbol o)

cmpSym :: CmpOp -> String
cmpSym = \case Lt -> "<"; Gt -> ">"; Le -> "<="; Ge -> ">="; Eq -> "=="; Ne -> "!="

cmpCond :: CmpOp -> O.Condition
cmpCond = \case Lt -> O.Less; Gt -> O.Greater; Le -> O.LessEqual; Ge -> O.GreaterEqual; Eq -> O.Equal; Ne -> O.NotEqual

negateCmpOp :: CmpOp -> CmpOp
negateCmpOp = \case Lt -> Ge; Le -> Gt; Gt -> Le; Ge -> Lt; Eq -> Ne; Ne -> Eq

flipCmpOp :: CmpOp -> CmpOp
flipCmpOp = \case Lt -> Gt; Gt -> Lt; Le -> Ge; Ge -> Le; Eq -> Eq; Ne -> Ne

negateCond :: O.Condition -> O.Condition
negateCond = \case
  O.Less -> O.GreaterEqual
  O.GreaterEqual -> O.Less
  O.Greater -> O.LessEqual
  O.LessEqual -> O.Greater
  O.Equal -> O.NotEqual
  O.NotEqual -> O.Equal
  O.UnsignedBelow -> O.UnsignedAboveEqual
  O.UnsignedAboveEqual -> O.UnsignedBelow
  O.Overflow -> O.NoOverflow
  O.NoOverflow -> O.Overflow
  O.UnsignedAbove -> O.UnsignedBelowEqual
  O.UnsignedBelowEqual -> O.UnsignedAbove

-- typeid and variant both in [0, 2^31): the two sign-extended words
-- compare equal exactly when the one 64-bit header word does
headerFits :: Int -> Int -> Bool
headerFits t c = t >= 0 && c >= 0 && t < 2147483648 && c < 2147483648

nullarySymbol :: Int -> Int -> Se AddressSymbol
nullarySymbol t v = case (t, v) of
  (0, 0) -> pure (StaticObject "fpr_unit")
  (1, 0) -> pure (StaticObject "fpr_false")
  (1, 1) -> pure (StaticObject "fpr_true")
  _ -> do
    modify (\s -> s {selNullaries = S.insert (t, v) (selNullaries s)})
    pure (StaticObject (".Lnul_" ++ show t ++ "_" ++ show v))

entryBlock :: String -> Fn -> Block
entryBlock tag fn = case [b | b <- fnBlocks fn, bId b == fnEntry fn] of
  (b : _) -> b
  [] -> error (tag ++ ": missing entry block " ++ show (fnEntry fn))

-- the saved callee-saved registers as frame objects, one word each,
-- adjacent in creation order
savedObjs :: [Phys] -> [FrameObj]
savedObjs saved = [FrameObj (FrameRef (negate (k + 1))) 8 8 (SavedRegister p) False False | (k, Phys p) <- zip [0 ..] saved]

-- the frame the runtime's headroom can absorb before the entry check runs:
-- half of FPR_STACK_HEADROOM (64 KiB, runtime/actors.c)
frameCeiling :: Int
frameCeiling = 32768

-- ---- shared whole-function selection facts -----------------------------

data SelectFacts = SelectFacts
  { sfUses :: M.Map VId Int,
    sfBlockParams :: M.Map BId [VReg],
    sfConsts :: M.Map VId Integer,
    sfTagSrc :: M.Map VId VId,
    sfTagOnlyConsts :: S.Set VId,
    sfLazyTags :: S.Set VId,
    sfReusedFits :: M.Map BId VId,
    sfReusedArith :: S.Set VId
  }

computeSelectFacts :: Fn -> SelectFacts
computeSelectFacts fn = SelectFacts uses params consts tagSrc tagOnlyConsts lazyTags reusedFits reusedArith
  where
    ops = [o | blk <- fnBlocks fn, Instr _ o <- bInstrs blk]
    terms = concat [termUses (bTerm blk) | blk <- fnBlocks fn]
    termSet = S.fromList terms
    uses = M.fromListWith (+) [(u, 1) | u <- terms ++ concatMap opUses ops]
    params = M.fromList [(bId blk, [vreg v | (v, _) <- bParams blk]) | blk <- fnBlocks fn]
    -- exact Int operations know a TVal is small when it is `OTag` of a raw
    -- Int (a TInt always fits); such a tag is made only where a slow path
    -- needs the word, when every use of it is one of those operations
    consts = M.fromList [(v, n) | blk <- fnBlocks fn, Instr (Just (v, _)) (OConstInt n) <- bInstrs blk]
    tagSrc = M.fromList [(v, u) | blk <- fnBlocks fn, Instr (Just (v, TVal)) (OTag u) <- bInstrs blk]
    smallAware o = case o of OArithVal {} -> True; OBitVal {} -> True; OCmpVal {} -> True; OEqVal {} -> True; _ -> False
    tagOnlyConsts = S.fromList
      [ v
      | v <- M.keys consts,
        S.notMember v termSet,
        let users = [o | o <- ops, v `elem` opUses o],
        not (null users),
        all (\o -> case o of OTag _ -> True; _ -> False) users
      ]
    lazyTags = S.fromList
      [ v
      | v <- M.keys tagSrc,
        S.notMember v termSet,
        let users = [o | o <- ops, v `elem` opUses o],
        not (null users),
        all smallAware users
      ]
    -- G11: when a fused OArithFits branches to a single-predecessor ok block
    -- whose first instruction is the matching OArithU, compute OArithFits
    -- directly into that result vreg and skip the duplicate OArithU.
    byId = M.fromList [(bId blk, blk) | blk <- fnBlocks fn]
    predCount = M.fromListWith (+) [(dst, 1 :: Int) | blk <- fnBlocks fn, (dst, _) <- termSuccs (bTerm blk)]
    reusedFits = M.fromList
      [ (bId blk, r)
      | blk <- fnBlocks fn,
        Instr (Just (p, _)) (OArithFits o a b') : _ <- [reverse (bInstrs blk)],
        o `elem` [Add, Sub, Mul],
        TCondBr p' t [] e [] <- [bTerm blk],
        p == p',
        M.lookup p uses == Just 1,
        t /= e,
        t /= bId blk,
        t /= fnEntry fn,
        M.lookup t predCount == Just 1,
        Just tb <- [M.lookup t byId],
        null (bParams tb),
        Instr (Just (r, TInt)) (OArithU o' a' b'') : _ <- [bInstrs tb],
        o' == o,
        (a' == a && b'' == b') || (o `elem` [Add, Mul] && a' == b' && b'' == a)
      ]
    reusedArith = S.fromList (M.elems reusedFits)

-- Shared 64-bit selection driver: validates policy, prepares initial Sel state
-- and SelectFacts, pairs each block with its fallthrough successor, and runs
-- the target's block selector.
runSelect :: String -> Policy -> Fn -> (SelectFacts -> [(Block, Maybe BId)] -> Se ()) -> Either String (SFn, S.Set VReg, S.Set (Int, Int), S.Set String, S.Set Integer)
runSelect tag policy fn body = do
  validatePolicy policy
  when (polProfile policy `elem` [Builtin, Builtin32, BuiltinArc]) (Left "builtin native lowering requires RISC-V")
  unless (policyWidth policy == W64) (Left "this native target requires the 64-bit word policy")
  let maxV = maximum (0 : [n | b <- fnBlocks fn, (VId n, _) <- blockDefs b]) + 1
      tyMap = M.fromList (concatMap blockDefs (fnBlocks fn))
      managed0 = S.fromList [vreg v | (v, TVal) <- M.toList tyMap]
      params = [vreg v | (v, _) <- bParams (entryBlock tag fn)]
      st0 = Sel maxV 0 [] managed0 S.empty S.empty S.empty
      facts = computeSelectFacts fn
      following = zip (fnBlocks fn) (map (Just . bId) (drop 1 (fnBlocks fn)) ++ [Nothing])
  when (length params > arityCeiling) (Left ("arity above " ++ show arityCeiling))
  (_, st) <- runStateT (body facts following) st0
  pure (SFn (fnName fn) params (reverse (selItems st)), selManaged st, selNullaries st, selStrings st, selBigInts st)

-- Validate the entry/tick prefix of a block and emit the corresponding
-- entry or mid-function tick pseudos, returning the remaining body instructions.
checkBlockEntry :: Policy -> Bool -> (Protocol.EntryChecks -> Label -> SInstr) -> Block -> Se [Instr]
checkBlockEntry policy isEntry mkEntry b = do
  let (entryOps, rest) = span (\(Instr _ op) -> op `elem` [OStackCheck, OSafepoint]) (bInstrs b)
      stack = OStackCheck `elem` [op | Instr _ op <- entryOps]
      fuel = OSafepoint `elem` [op | Instr _ op <- entryOps]
  forM_ rest $ \(Instr _ op) -> when (op == OStackCheck) (refuse "a stack check that is not the first instruction of the entry block")
  if isEntry
    then do
      when (not stack && polStackCheck policy == StackCheckEveryEntry) (refuse "the entry block has no stack check under a policy that checks every entry")
      when (not fuel && polFuel policy) (refuse "the entry block has no fuel tick under a policy with fuel")
      forM_ (Protocol.entryChecks stack fuel) $ \checks -> freshL "entry" >>= emitI . mkEntry checks
    else do
      when stack (refuse "a stack check outside the entry block")
      -- an inlined callee's tick ($fuel) at the start of a non-entry block
      forM_ entryOps $ \_ -> freshL "tick" >>= emitI . mkEntry Protocol.FuelOnly
  pure rest

-- block parameters are assigned in parallel: a cycle is broken with a
-- fresh temporary
parallelMovesWith :: (VReg -> VReg -> SInstr) -> [(VReg, VReg)] -> Se ()
parallelMovesWith movI = go . filter (uncurry (/=))
  where
    go [] = pure ()
    go ms@((d0, s0) : msRest) = case [m | m@(d, _) <- ms, d `notElem` map snd ms] of
      ((d, s) : _) -> emitI (movI d s) >> go (filter (/= (d, s)) ms)
      [] -> do
        t <- freshV True -- a tagged word may travel through it
        emitI (movI t s0)
        go ((d0, t) : [(d', if s' == s0 then t else s') | (d', s') <- msRest])

-- A two-way branch given the jump taken when the condition holds and the
-- jump taken when it does not. Whichever target is laid out next is fallen
-- into; a side with no block-parameter moves is branched to directly, and
-- only an edge with moves on both sides gets a block of its own. The moves
-- come after the branch, so a comparison's flags are read before them.
condBranchWith ::
  (VReg -> VReg -> SInstr) ->
  (Label -> SInstr) ->
  M.Map BId [VReg] ->
  Maybe BId ->
  (Label -> SInstr) ->
  (Label -> SInstr) ->
  BId ->
  [VId] ->
  BId ->
  [VId] ->
  Se ()
condBranchWith movI jumpI paramsMap next whenTrue whenFalse t as e bs = case (null movesT, null movesE) of
  (True, True)
    | Just e == next -> emitI (whenTrue (blockLabel t))
    | Just t == next -> emitI (whenFalse (blockLabel e))
    | otherwise -> emitI (whenTrue (blockLabel t)) >> emitI (jumpI (blockLabel e))
  (True, False) -> do
    emitI (whenTrue (blockLabel t))
    parallelMovesWith movI movesE
    jumpOn e
  (False, True) -> do
    emitI (whenFalse (blockLabel e))
    parallelMovesWith movI movesT
    jumpOn t
  (False, False) -> do
    edge <- freshL "edge"
    emitI (whenTrue edge)
    parallelMovesWith movI movesE
    emitI (jumpI (blockLabel e))
    emitL edge
    parallelMovesWith movI movesT
    jumpOn t
  where
    moves _ [] = []
    moves target args = filter (uncurry (/=)) (zip (M.findWithDefault [] target paramsMap) (map vreg args))
    movesT = moves t as
    movesE = moves e bs
    jumpOn target = unless (Just target == next) (emitI (jumpI (blockLabel target)))

-- ---- shared bounds-analysis token helpers ------------------------------

isAsmInstruction :: String -> Bool
isAsmInstruction l = case dropWhile (== ' ') l of
  "" -> False
  '#' : _ -> False
  '.' : _ -> False
  t -> last t /= ':'

boundsTokOf :: Int -> BumpRefills -> Item -> [String] -> [Tok]
boundsTokOf _ _ (ILabel (Label l)) _ = [TLabel l]
boundsTokOf refillExtra pools (I i) ls =
  [ TIns
      { tCost = length [() | l <- ls, isAsmInstruction l] + (case bumpRefill pools i of Just _ -> refillExtra; Nothing -> 0),
        tFlow = case siControl i of
          Next -> FNext
          CondTo ls' -> FCond [l | Label l <- ls']
          JumpTo (Label l) -> FJump l
          Return -> FExit,
        tReset = any callSafepoint (siCalls i),
        tCCalls = length (filter callRuntime (siCalls i))
      }
  ]
