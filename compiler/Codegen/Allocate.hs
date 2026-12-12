{-# LANGUAGE LambdaCase #-}
-- Codegen.Allocate: a linear-scan register allocator over the selected
-- stream (docs/2026-10-20-TYPED-NATIVE-IR-PLAN.md, milestone M3), replacing
-- M2's conservative placement (Codegen.Allocate) in the native pipeline.
--
-- The contract it keeps (docs/2026-10-21-NATIVE-IR-CONTRACTS.md, "Scheduler,
-- hart and stack boundary"; docs/2026-10-19-REGISTER-ALLOCATION.md 3.2/3.3):
--
--   * a value that is live across an instruction with a call (a generated
--     call, a C primitive, the fuel tick, the stack check, a slow path's
--     primitive) is in a register of the target's callee-saved budget (the
--     set the scheduler's context switch preserves: x19..x27 on AArch64,
--     rbx and r12..r15 on x86-64) or in a frame slot, never anywhere else;
--     a value that crosses no such point may take a caller-saved register;
--   * each value keeps its register class. A floating-point bank is
--     admitted only when the target supplies it; floats crossing calls
--     require the same scheduler-preserved budget as integer values;
--   * a value never sits in a register an instruction inside its live range
--     names for another purpose (a fixed operand, an implicit use or
--     definition, a clobber); fixed operands are met by copies around the
--     instruction, resolved as parallel copies so staging the arguments of
--     a call or a tail transfer can permute registers safely;
--   * a tied definition (x86-64's two-address forms) is realised by copying
--     the tied use into the destination register first, which is skipped
--     when the use dies there and shares the register;
--   * a spilled value lives in a frame slot for its whole range; two
--     spilled values share a slot only when their ranges do not overlap
--     and the slots agree in size, alignment and managed status (an
--     escaping slot is never shared, Codegen.Frame);
--   * registers of the callee-saved budget that the function uses are
--     reported so the target saves exactly those in its prologue;
--   * a self tail call (a tail transfer to the function's own symbol) is,
--     when the target asks for it, a loop: a parallel copy of the
--     arguments into the parameters, then a jump to a label placed after
--     the stack check and before the fuel tick, so the frame and the saved
--     registers are kept and the tick still runs once per iteration (the
--     retired text generator form, docs/2026-10-19-REGISTER-ALLOCATION.md
--     3.4); the entry sequence's two calls keep their declared clobbers.
--
-- The scan is the classic one (Poletto and Sarkar) with an access-count
-- spill choice: intervals in start order, the first free allowed
-- register, otherwise the active interval with the fewest accesses
-- (definitions and uses: what a spill costs in stores and reloads) is
-- evicted to a slot when it has fewer than the new one, else the new one
-- is spilled.  It is an initial allocator: no interval
-- splitting, no use-density weighting, no coalescing beyond the tied and
-- dying-use cases.  Those are named in the M3 page as the next steps.
--
-- `checkAllocation` is the independent oracle: it recomputes liveness over
-- PHYSICAL registers in the output stream and refuses a stream in which a
-- clobbered register is live out of its clobbering instruction, or a
-- register outside the preserved set is live across a call.
module Codegen.Allocate
  ( AllocConfig (..), Allocation (..), Stats (..), Loc (..), Place (..),
    allocateFn, checkAllocation, statsLine, resolveCopies, liveAcross, forwardStores,
    Placement (..), placeInSlots,
  ) where

import Codegen.Frame
import Codegen.Liveness
import qualified Codegen.Opcode as Opcode
import Codegen.Selected
import Codegen.Protocol (splitEntryChecks)
import Control.Monad (forM_, unless, when)
import Data.List (foldl', nub, sortOn, (\\))
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S

data Loc = InReg Phys | InSlot FrameRef deriving (Eq, Ord, Show)

data AllocConfig = AllocConfig
  { acCalleeSaved :: [Phys], -- the scheduler-preserved budget, in preference order
    acCallerSaved :: [Phys], -- allocatable caller-saved registers, in preference order
    acScratch :: [Phys], -- never allocated: reloads of spilled operands, dead definitions, copy cycles (at least two)
    acPreserved :: [Phys], -- what survives a call beyond the budget: the frame pointer, the stack pointer, the hart register
    acArrival :: [VReg] -> [SInstr], -- how the parameters arrive: fixed definitions in the argument registers, loads of the cells
    acLoad :: Phys -> FrameRef -> SInstr, -- register <- slot; flag-neutral
    acStore :: Phys -> FrameRef -> SInstr, -- slot <- register; flag-neutral
    acMove :: Phys -> Phys -> SInstr, -- destination <- source; flag-neutral
    acSlot :: Int -> VReg -> FrameObj, -- slot n for a value like v (size, alignment, managed status)
    acEarlyDef :: SInstr -> Bool, -- the expansion may write a definition before it has read every use
    acClassOf :: Phys -> Maybe RegClass,
    acSelfLoop :: Maybe CodeSymbol, -- the function's own symbol: a tail transfer to it becomes a loop
    -- C9 stage 2 (docs/perf/2026-11-17-REGALLOC-DESIGN.md): a selected move
    -- with a spilled side is the store or the load itself (no scratch hop),
    -- and a reload straight after the spill store of the same register is
    -- dropped (the register still holds the value)
    acSpillMoves :: Bool,
    -- C9 stage 2: a cold call that preserves every register it is not
    -- handed (a live-set slow path): a value crossing it may sit in one of
    -- its fixed argument registers, and is then saved to a frame slot and
    -- reloaded around that call only; the scan still prefers other registers
    acColdCall :: SInstr -> Bool
  }

data Stats = Stats
  { stValues :: Int, -- virtual registers with a live range
    stInRegister :: Int,
    stSpilled :: Int,
    stSlots :: Int, -- spill slots after sharing
    stReloads :: Int, -- loads of spilled operands
    stSpillStores :: Int, -- stores of spilled definitions
    stCopies :: Int, -- register-to-register moves inserted
    stCrossing :: Int, -- values live across a call
    stLoops :: Int -- self tail calls turned into loops
  }
  deriving (Eq, Show)

statsLine :: Stats -> String
statsLine s =
  "values=" ++ show (stValues s) ++ " regs=" ++ show (stInRegister s) ++ " spills=" ++ show (stSpilled s)
    ++ " slots=" ++ show (stSlots s) ++ " reloads=" ++ show (stReloads s) ++ " stores=" ++ show (stSpillStores s)
    ++ " copies=" ++ show (stCopies s) ++ " crossing=" ++ show (stCrossing s) ++ " loops=" ++ show (stLoops s)

data Allocation = Allocation
  { alBody :: [Item], -- the physical stream: the arrival, the copies, the loads and stores; no virtual operand remains
    alSaved :: [Phys], -- the callee-saved registers used, in budget order
    alSlots :: [FrameObj], -- the spill slots, in creation order
    alLocs :: M.Map VReg Loc, -- where each live value is
    alStats :: Stats
  }

-- a copy's end point
data Place = PR Phys | PS FrameRef deriving (Eq, Ord, Show)

allocateFn :: AllocConfig -> SFn -> Either String Allocation
allocateFn cfg fn = do
  let here = "allocate " ++ sfName fn ++ ": "
  (looped, nloops) <- loopForm cfg here fn
  let stream = map I (acArrival cfg (sfParams fn)) ++ looped
      lv = analyseLiveness stream
      instrs = lvInstrs lv
      ivs = lvIntervals lv
  classes <- validateAllocClasses cfg here instrs
  let ctx = buildAllocScanCtx cfg lv classes
      order = sortOn (\(v, iv) -> (ivStart iv, ivEnd iv, v)) (M.toList ivs)
      assigned = scanIntervals ctx order
      spilled = [(v, iv) | (v, iv) <- order, M.lookup v assigned == Just Nothing]
      (slotObjs, homes) = assignSpillSlots cfg spilled
      locOf v = case M.lookup v assigned of
        Just (Just r) -> Just (InReg r)
        Just Nothing -> Just (InSlot (homes M.! v))
        Nothing -> Nothing -- dead: defined, never used
      (extraSlots, saveSlotsAt) = planColdCallSaves ctx locOf (length slotObjs)
  body <- rewriteStream cfg here locOf saveSlotsAt stream
  let noted n = length [() | I x <- body, siAllocation x == Just n]
      stats =
        Stats
          { stValues = M.size ivs,
            stInRegister = length [() | Just (Just _) <- map (`M.lookup` assigned) (M.keys ivs)],
            stSpilled = length spilled,
            stSlots = length slotObjs + length extraSlots,
            stReloads = noted Reload,
            stSpillStores = noted SpillStore,
            stCopies = noted RegisterCopy,
            stCrossing = length [() | v <- M.keys ivs, crossesCallIn ctx v],
            stLoops = nloops
          }
      saved = [r | r <- acCalleeSaved cfg, Just r `elem` M.elems assigned]
  pure
    Allocation
      { alBody = body,
        alSaved = saved,
        alSlots = slotObjs ++ extraSlots,
        alLocs = M.fromList [(v, l) | v <- M.keys ivs, Just l <- [locOf v]],
        alStats = stats
      }

-- The loop form of the self tail calls.  A tail transfer whose symbol is
-- the function's own and whose fixed arguments are as many as the
-- parameters becomes a parallel copy into the parameters (a cycle broken
-- with a fresh virtual register) and a jump to the loop label, which sits
-- after the entry block's stack check and before its tick: the frame is
-- constant, so the check runs once; the tick runs once per iteration, as
-- the re-entry did.  The combined entry pseudo is split into its two
-- halves for that, each keeping its implicit definitions and clobbers.
loopForm :: AllocConfig -> String -> SFn -> Either String ([Item], Int)
loopForm cfg here fn = case acSelfLoop cfg of
  Nothing -> pure (sfBody fn, 0)
  Just self
    | null (selfCalls self) -> pure (sfBody fn, 0)
    | otherwise -> do
        when (loopLabel `elem` itemLabels (sfBody fn)) (Left (here ++ "the loop label is already defined"))
        body <- splitEntry (sfBody fn)
        rewritten <- rewriteCalls self [] body
        pure (rewritten, length (selfCalls self))
  where
    loopLabel = Label "m3loop"
    params = sfParams fn
    -- Parameters beyond the register bank arrive through named TLS cells
    -- (x64's seventh/eighth) or indexed hart cells (arguments 9..64 on all
    -- targets). Recover their staged values before replacing a self tail.
    cellKey (OC _) = True
    cellKey (OI _) = True
    cellKey _ = False
    cells = [(p,key) | i <- acArrival cfg params, siOpcode i `elem` map Opcode.Common [Opcode.LoadCell,Opcode.LoadSpill],
                       OV p _ <- siDefs i, key <- siUses i, cellKey key]
    nfixed = length params - length cells
    isSelf self i = siOpcode i == Opcode.Common Opcode.TailJump && take 1 (siUses i) == [OCode self] && length [() | OV _ (Fix _) <- siUses i] == nfixed
    selfCalls self = [i | I i <- sfBody fn, isSelf self i]
    isCellStore i sym = null (siDefs i) && null (siCalls i) && siControl i == Next && case siUses i of
      [OV _ _, key] -> key == sym && siOpcode i == Opcode.Common (case sym of OC _ -> Opcode.StoreCell; _ -> Opcode.StoreSpill)
      _ -> False
    maxV = nextVReg fn
    -- the entry pseudo is the first instruction of the body (after the
    -- entry block's label); the label goes between its halves
    splitEntry items = case break isInstr items of
      (labels, I e : rest)
        | Just (stack, fuel) <- splitEntryChecks e ->
            pure (labels ++ map I stack ++ [ILabel loopLabel] ++ map I fuel ++ rest)
        | siOpcode e == Opcode.Common Opcode.EntryStatic -> pure (labels ++ [I e, ILabel loopLabel] ++ rest)
      _ -> Left (here ++ "a self tail call in a function without an entry sequence")
    isInstr = \case I _ -> True; _ -> False
    vmove d src = (acMove cfg (Phys "") (Phys "")) {siDefs = [OV d (Any GPR)], siUses = [OV src (Any GPR)]}
    -- walk with the items already emitted (reversed) at hand, so a self
    -- call can take back the cell stores just before it
    rewriteCalls _ acc [] = pure (reverse acc)
    rewriteCalls self acc (I i : rest)
      | isSelf self i = do
          let fixedArgs = [v | OV v (Fix _) <- siUses i]
              takeCells [] done = pure ([], done)
              takeCells ((_, sym) : more) done = case done of
                (I st : before) | isCellStore st sym -> do
                  (vs, remaining) <- takeCells more before
                  pure ([v | OV v _ <- siUses st] ++ vs, remaining)
                _ -> Left (here ++ "a self tail call without the staged cell argument " ++ show sym)
          (cellArgs, acc1) <- takeCells (reverse cells) acc
          let args = fixedArgs ++ reverse cellArgs
          when (length args /= length params) (Left (here ++ "a self tail call with the wrong number of arguments"))
          let items = map I (parallel (zip params args)) ++ [I ((plainOpcode (Opcode.Common Opcode.JumpLoop) [] [OL loopLabel]) {siControl = JumpTo loopLabel})]
          rewriteCalls self (reverse items ++ acc1) rest
    rewriteCalls self acc (it : rest) = rewriteCalls self (it : acc) rest
    -- block parameters are assigned in parallel: a cycle is broken with a
    -- fresh virtual register (as the selectors' parallelMoves does)
    parallel = go . filter (uncurry (/=))
      where
        go [] = []
        go ms@((d0, src0) : msRest) = case [m | m@(d, _) <- ms, d `notElem` map snd ms] of
          ((d, src) : _) -> vmove d src : go (filter (/= (d, src)) ms)
          [] ->
            let t = VReg maxV
             in vmove t src0 : go ((d0, t) : [(d2, if s2 == src0 then t else s2) | (d2, s2) <- msRest])

-- one instruction: the copies before it, the instruction over physical
-- registers, the copies after it
rewrite :: AllocConfig -> String -> (VReg -> Maybe Loc) -> Pos -> SInstr -> Either String [Item]
rewrite cfg here locOf pos i
  | acSpillMoves cfg, Just (d, s, cls) <- plainMove cfg i =
      case (locOf d, locOf s) of
        (Just (InSlot ds), Just (InReg r)) | acClassOf cfg r == Just cls ->
          pure [I ((acStore cfg r ds) {siAllocation = Just SpillStore})]
        (Just (InReg r), Just (InSlot ss)) | acClassOf cfg r == Just cls ->
          pure [I ((acLoad cfg r ss) {siAllocation = Just Reload})]
        (Just (InSlot ds), Just (InSlot ss)) | ds == ss -> pure []
        _ -> rewriteOne cfg here locOf pos i
  | otherwise = rewriteOne cfg here locOf pos i

-- a selected register move between two unconstrained values of one class,
-- with no other effect (what `acMove` makes): its spilled side can be the
-- frame access itself
plainMove :: AllocConfig -> SInstr -> Maybe (VReg, VReg, RegClass)
plainMove cfg i = case (siDefs i, siUses i) of
  ([OV d (Any c)], [OV s (Any c')])
    | c == c', siFlags i == FlagsNone, siControl i == Next, null (siCalls i),
      null (siImplicitDefs i), null (siImplicitUses i), null (siClobbers i),
      (r : _) <- [q | q <- acCalleeSaved cfg ++ acCallerSaved cfg, acClassOf cfg q == Just c],
      siOpcode i == siOpcode (acMove cfg r r) -> Just (d, s, c)
  _ -> Nothing

-- A reload that directly follows the spill store of the same register into
-- the same slot reads back what the register still holds: drop it.  Only
-- adjacent pairs (nothing between them can have written the register).
forwardStores :: [Item] -> [Item]
forwardStores = go
  where
    go (I st : I ld : rest)
      | siAllocation st == Just SpillStore, siAllocation ld == Just Reload,
        [OP r, OF ref 0] <- siUses st, [OP r'] <- siDefs ld, [OF ref' 0] <- siUses ld,
        r == r', ref == ref', null (siImplicitDefs ld) = go (I st : rest)
    go (x : rest) = x : go rest
    go [] = []

rewriteOne :: AllocConfig -> String -> (VReg -> Maybe Loc) -> Pos -> SInstr -> Either String [Item]
rewriteOne cfg here locOf _ i = do
  let scratch = acScratch cfg
      earlyDef = acEarlyDef cfg i
      uses = siUses i
      -- the tied definition, if any: its use operand and the destination register
      tied = [(d, k) | OV d (Tied k) <- siDefs i]
  when (length tied > 1) (Left (here ++ siOp i ++ ": two tied definitions"))
  let tiedUse = case tied of
        [(_, k)] -> case uses !! k of
          OV u _ -> Just u
          _ -> Nothing
        _ -> Nothing
      locUse u = case locOf u of
        Just l -> Right l
        Nothing -> Left (here ++ siOp i ++ ": " ++ show u ++ " is used but has no live range")
  -- registers for the spilled uses, the tied destination first
  (rd, scratch1) <- case tied of
    [(d, _)] -> case locOf d of
      Just (InReg r) -> pure (Just r, scratch)
      _ -> case scratch of
        (s : rest) -> pure (Just s, rest)
        [] -> Left (here ++ siOp i ++ ": no scratch register for the tied definition")
    _ -> pure (Nothing, scratch)
  tiedLoc <- maybe (pure Nothing) (fmap Just . locUse) tiedUse
  let step (acc, pool, pre) o = case o of
        OV u c
          | Just u == tiedUse, Just r <- rd -> pure (acc ++ [OP r], pool, pre) -- the tied use travels in the destination
          | otherwise -> do
              l <- locUse u
              case c of
                Fix r -> pure (acc ++ [OP r], pool, pre ++ [(PR r, toPlace l)])
                Any cls -> case l of
                  InReg r -> pure (acc ++ [OP r], pool, pre)
                  InSlot s -> case filter ((== Just cls) . acClassOf cfg) pool of
                    (sc : _) -> pure (acc ++ [OP sc], filter (/= sc) pool, pre ++ [(PR sc, PS s)])
                    [] -> Left (here ++ siOp i ++ ": no scratch register free for a reload")
                Tied _ -> Left (here ++ siOp i ++ ": a tied use operand")
        _ -> pure (acc ++ [o], pool, pre)
  (uses', pool1, pre0) <- foldlM step ([], scratch1, []) uses
  -- the tied destination is written before the instruction reads its
  -- other operands: it may share a register with none of them (checked
  -- here, independently of the scan's constraint and of resolveCopies)
  case (rd, tied) of
    (Just r, [(_, k)]) -> do
      -- an operand that is the tied use's own value travels in the
      -- destination (`x * x`): that sharing is the point, not a collision
      let other j = j /= k && case uses !! j of
            OV u _ -> Just u /= tiedUse
            _ -> True
      when (r `elem` ([q | (j, OP q) <- zip [0 :: Int ..] uses', other j] ++ siImplicitUses i)) $
        Left (here ++ siOp i ++ ": the tied destination " ++ show r ++ " is also another operand's register")
    _ -> pure ()
  -- the tied copy: the use into its destination (a load when spilled)
  let preTied = case (rd, tiedLoc) of
        (Just r, Just l) | toPlace l /= PR r -> [(PR r, toPlace l)]
        _ -> []
      pre = preTied ++ pre0
      useScratch = [s | OP s <- uses', s `elem` scratch] ++ [r | Just r <- [rd], r `elem` scratch]
      defPool = filter (\r -> Just r /= rd) (if earlyDef then scratch \\ useScratch else pool1 ++ (scratch \\ pool1))
  -- definitions
  let dstep (acc, pool, post) o = case o of
        OV d c -> case c of
          Tied _ -> case rd of
            Just r -> pure (acc ++ [OP r], pool, post ++ [(PS s, PR r) | Just (InSlot s) <- [locOf d]])
            Nothing -> Left (here ++ siOp i ++ ": tied without a destination")
          Fix r -> pure (acc ++ [OP r], pool, post ++ case locOf d of
            Just (InReg r') | r' /= r -> [(PR r', PR r)]
            Just (InSlot s) -> [(PS s, PR r)]
            _ -> [])
          Any cls -> case locOf d of
            Just (InReg r) -> pure (acc ++ [OP r], pool, post)
            Just (InSlot s) -> case filter ((== Just cls) . acClassOf cfg) pool of
              (sc : _) -> pure (acc ++ [OP sc], filter (/= sc) pool, post ++ [(PS s, PR sc)])
              [] -> Left (here ++ siOp i ++ ": no scratch register free for a spilled definition")
            Nothing -> case filter ((== Just cls) . acClassOf cfg) pool of -- dead: written and dropped
              (sc : _) -> pure (acc ++ [OP sc], filter (/= sc) pool, post)
              [] -> Left (here ++ siOp i ++ ": no scratch register free for a dead definition")
        _ -> pure (acc ++ [o], pool, post)
  (defs', _, post) <- foldlM dstep ([], defPool, []) (siDefs i)
  preItems <- resolveCopies cfg here pre
  postItems <- resolveCopies cfg here post
  -- an instruction that leaves the function defines nothing (checked in M2 placement too)
  case siControl i of
    Return | not (null post) -> Left (here ++ siOp i ++ ": a return or tail transfer defines a value")
    _ -> pure ()
  unless (all neutral (preItems ++ postItems)) (Left (here ++ "a copy changes flags, control flow or calls"))
  let placed = i {siDefs = defs', siUses = uses'}
      -- a selected move whose two sides share a register (the source dies
      -- there) is nothing
      identity = case (siDefs placed, siUses placed) of
        ([OP d], [OP s']) -> d == s' && siOpcode placed == siOpcode (acMove cfg d s') && siFlags placed == FlagsNone && null (siCalls placed) && siControl placed == Next
        _ -> False
  pure (map I preItems ++ [I placed | not identity] ++ map I postItems)
  where
    toPlace = \case InReg r -> PR r; InSlot s -> PS s
    neutral x = siFlags x == FlagsNone && siControl x == Next && null (siCalls x)
    foldlM f z xs = foldl' (\m x -> m >>= \acc -> f acc x) (Right z) xs

-- parallel copies: stores first (their sources are read before any
-- register is written), then register destinations in an order where a
-- destination is not a pending source, cycles broken through a scratch
-- register that is neither a source nor a destination
resolveCopies :: AllocConfig -> String -> [(Place, Place)] -> Either String [SInstr]
resolveCopies cfg here raw = do
  let moves = nub [m | m@(d, s) <- raw, d /= s]
      dests = map fst moves
  when (length (nub dests) /= length dests) (Left (here ++ "two copies into one place"))
  forM_ moves $ \case
    (PS _, PS _) -> Left (here ++ "a slot-to-slot copy")
    _ -> pure ()
  let stores = [(acStore cfg r s) {siAllocation = Just SpillStore} | (PS s, PR r) <- moves]
      regMoves = [(d, s) | (PR d, s) <- moves]
  rest <- schedule regMoves
  pure (stores ++ rest)
  where
    schedule [] = pure []
    schedule pending =
      let sources = [s | (_, PR s) <- pending]
       in case [m | m@(d, _) <- pending, d `notElem` sources] of
            (m@(d, s) : _) -> (emit d s :) <$> schedule (filter (/= m) pending)
            [] ->
              -- every destination is a source: a cycle (sources are all registers)
              let ((_, s) : _) = pending
                  -- A completed destination still holds a result. This also
                  -- includes identity copies removed above: using one as
                  -- cycle scratch would destroy that already-placed value.
                  used = S.fromList ([d' | (PR d', _) <- raw] ++ sources)
               in case [t | t <- acScratch cfg, S.notMember t used, case s of PR sr -> acClassOf cfg t == acClassOf cfg sr; _ -> False] of
                    (t : _) -> case s of
                      PR sr ->
                        let pending' = [(d', if s' == PR sr then PR t else s') | (d', s') <- pending]
                         in (emit t (PR sr) :) <$> schedule pending'
                      PS _ -> Left (here ++ "internal: a slot in a copy cycle")
                    [] -> Left (here ++ "no scratch register free to break a copy cycle")
    emit d (PR s) = (acMove cfg d s) {siAllocation = Just RegisterCopy}
    emit d (PS s) = (acLoad cfg d s) {siAllocation = Just Reload}

-- The independent oracle over the physical stream: liveness of physical
-- registers, then (1) no clobbered register is live out of the
-- instruction that clobbers it, (2) nothing outside the preserved set is
-- live across an instruction with a call, (3) float registers crossing a
-- call belong to the explicitly preserved bank.  The arrival's registers are the function's live-in set
-- and are expected; a register live into the function that no instruction
-- defines is reported unless it is preserved (the hart register, sp, fp).
checkAllocation :: AllocConfig -> String -> [Item] -> Either String ()
checkAllocation cfg name items = do
  let key = M.fromList (zip regs [0 ..])
      regs = nub ([p | I i <- items, p <- physOf i] ++ acPreserved cfg ++ acCalleeSaved cfg)
      physOf i = [p | OP p <- siDefs i ++ siUses i] ++ siImplicitDefs i ++ siImplicitUses i ++ siClobbers i
      k p = key M.! p
      usesOf i = map k ([p | OP p <- siUses i] ++ siImplicitUses i)
      defsOf i = map k ([p | OP p <- siDefs i] ++ siImplicitDefs i ++ siClobbers i)
      sets = instrLiveSets usesOf defsOf items
      preserved = IS.fromList (map k (acCalleeSaved cfg ++ acPreserved cfg))
      name' p = case [r | (r, n) <- M.toList key, n == p] of (r : _) -> r; [] -> error "allocate: unknown register"
  forM_ (zip [0 :: Int ..] sets) $ \(n, (i, _, out)) -> do
    let where' = "checkAllocation " ++ name ++ " #" ++ show n ++ " " ++ siOp i ++ ": "
    forM_ (siClobbers i) $ \p -> when (IS.member (k p) out && not (any (\o -> o == OP p) (siDefs i))) $
      Left (where' ++ show p ++ " is clobbered and live afterwards")
    unless (all callPreserves (siCalls i)) $ do
      let across = [p | p <- IS.toList out, IS.notMember p (IS.fromList (defsOf i)), IS.notMember p preserved]
      unless (null across) $ Left (where' ++ "live across a call outside the preserved set: " ++ show (map name' across))
      let floats = [p | p <- IS.toList out, acClassOf cfg (name' p) == Just FPR, IS.notMember p preserved]
      unless (null floats) $ Left (where' ++ "a float register is live across a call")
  -- registers live into the function: the arrival's and the preserved ones only
  case sets of
    ((_, inn, _) : _) -> do
      let arrival = IS.fromList [k p | I i <- take 1 items, OP p <- siDefs i]
          stray = [name' p | p <- IS.toList inn, IS.notMember p preserved, IS.notMember p arrival]
      unless (null stray) $ Left ("checkAllocation " ++ name ++ ": read before written: " ++ show stray)
    [] -> pure ()

-- The physical registers live across each instruction of an allocated
-- stream (live out and not written by it), in stream order with the
-- labels skipped: what a register-preserving call has to keep for the
-- code after it (C9 stage 1, x86-64's live-set slow paths).  The same
-- physical dataflow `checkAllocation` uses.
liveAcross :: [Item] -> [(SInstr, [Phys])]
liveAcross items =
  [ (i, [name' p | p <- IS.toList out, IS.notMember p (IS.fromList (defsOf i))])
  | (i, _, out) <- instrLiveSets usesOf defsOf items ]
  where
    key = M.fromList (zip regs [0 ..])
    regs = nub [p | I i <- items, p <- physOf i]
    physOf i = [p | OP p <- siDefs i ++ siUses i] ++ siImplicitDefs i ++ siImplicitUses i ++ siClobbers i
    k p = key M.! p
    back = IM.fromList [(n, p) | (p, n) <- M.toList key]
    name' n = back IM.! n
    usesOf i = map k ([p | OP p <- siUses i] ++ siImplicitUses i)
    defsOf i = map k ([p | OP p <- siDefs i] ++ siImplicitDefs i ++ siClobbers i)

-- Conservative slot placement (formerly Codegen.Allocate)
data Placement = Placement
  { plScratch :: RegClass -> [Phys], -- scratch registers, in preference order
    plLoad :: Phys -> FrameRef -> SInstr, -- register <- slot; flags untouched
    plStore :: Phys -> FrameRef -> SInstr, -- slot <- register; flags untouched
    plSlot :: VReg -> FrameObj -- the slot a virtual register gets (size, class, root status)
  }

-- the placed function (no OV operands remain) and the frame objects it needs
placeInSlots :: Placement -> SFn -> Either String (SFn, [FrameObj])
placeInSlots pl fn = do
  let vregs = nub (sfParams fn ++ concat [map fst (instrVRegs i) | I i <- sfBody fn])
      slots = M.fromList [(v, plSlot pl v) | v <- vregs]
      slotOf v = foRef (slots M.! v)
  body <- concat <$> mapM (place slotOf) (sfBody fn)
  pure (fn {sfBody = body}, [slots M.! v | v <- vregs])
  where
    place _ (ILabel l) = pure [ILabel l]
    place slotOf (I i) = do
      let busy = siImplicitDefs i ++ siImplicitUses i ++ siClobbers i ++ [p | OV _ (Fix p) <- siDefs i ++ siUses i] ++ [p | OP p <- siDefs i ++ siUses i]
          here = "place " ++ sfName fn ++ " " ++ siOp i ++ ": "
      -- uses: fixed registers first, then scratch for the rest
      (useRegs, pool) <- assign here busy (plScratch pl) (siUses i)
      -- definitions: tied ones take their use's register, fixed their own,
      -- the rest fresh scratch (never one a use holds: a pseudo may write
      -- its definition before it has read every use)
      (defRegs, _) <- assignDefs here busy pool useRegs (siDefs i)
      let loads = [I (plLoad pl p (slotOf v)) | (OV v _, Just p) <- zip (siUses i) useRegs]
          stores = [I (plStore pl p (slotOf v)) | (OV v _, Just p) <- zip (siDefs i) defRegs]
          sub os rs = [maybe o OP r | (o, r) <- zip os rs]
          placed = i {siUses = sub (siUses i) useRegs, siDefs = sub (siDefs i) defRegs}
      unless (all (\(I transfer) -> siFlags transfer == FlagsNone
                      && siControl transfer == Next && null (siCalls transfer)) (loads ++ stores)) $
        Left (here ++ "slot transfer changes flags, control flow or calls")
      -- an instruction that reads flags must not have a definition store
      -- or a use load between it and the writer that sets them: loads and
      -- stores are flag-neutral by the Placement contract, so this holds;
      -- a tail transfer or return after stores would lose the value, so
      -- an instruction that leaves the function defines nothing
      case siControl i of
        Return | not (null stores) -> Left (here ++ "a return or tail transfer defines a value")
        _ -> pure ()
      pure (loads ++ [I placed] ++ stores)
    assign here busy scratch os = go os (scratch GPR, scratch FPR) []
      where
        go [] pool acc = pure (reverse acc, pool)
        go (o : rest) pool@(g, f) acc = case o of
          OV _ (Fix p) -> go rest pool (Just p : acc)
          OV _ (Any GPR) -> case g \\ busy of
            (p : _) -> go rest (filter (/= p) g, f) (Just p : acc)
            [] -> Left (here ++ "no scratch register of class GPR is free")
          OV _ (Any FPR) -> case f \\ busy of
            (p : _) -> go rest (g, filter (/= p) f) (Just p : acc)
            [] -> Left (here ++ "no scratch register of class FPR is free")
          OV _ (Tied _) -> Left (here ++ "a tied use operand")
          _ -> go rest pool (Nothing : acc)
    assignDefs here busy pool useRegs os = go os pool []
      where
        go [] p acc = pure (reverse acc, p)
        go (o : rest) p@(g, f) acc = case o of
          OV _ (Fix r) -> go rest p (Just r : acc)
          OV _ (Tied k) -> case drop k useRegs of
            (Just r : _) -> go rest p (Just r : acc)
            _ -> Left (here ++ "tied to an operand without a register")
          OV _ (Any GPR) -> case g \\ busy of
            (r : _) -> go rest (filter (/= r) g, f) (Just r : acc)
            [] -> Left (here ++ "no scratch register of class GPR is free for a definition")
          OV _ (Any FPR) -> case f \\ busy of
            (r : _) -> go rest (g, filter (/= r) f) (Just r : acc)
            [] -> Left (here ++ "no scratch register of class FPR is free for a definition")
          _ -> go rest p (Nothing : acc)

-- Helpers

data AllocScanCtx = AllocScanCtx
  { ascCfg :: AllocConfig,
    ascLv :: Liveness,
    ascByPos :: IM.IntMap SInstr,
    ascClasses :: M.Map VReg RegClass,
    ascGroups :: [(S.Set Phys, IM.IntMap SInstr)],
    ascCallPositions :: IM.IntMap SInstr,
    ascClobberPositions :: IM.IntMap SInstr,
    ascColdPositions :: IM.IntMap SInstr,
    ascBlockOfPos :: IM.IntMap Int,
    ascDepths :: IM.IntMap Int
  }

-- A class is admitted only when the target supplies its register bank.
validateAllocClasses :: AllocConfig -> String -> [(Pos, SInstr)] -> Either String (M.Map VReg RegClass)
validateAllocClasses cfg here instrs = do
  let classOfConstraint (Any c) = Just c
      classOfConstraint (Fix r) = acClassOf cfg r
      classOfConstraint (Tied _) = Nothing
      pairs = [(v, c) | (_, i) <- instrs, (v, k) <- instrVRegs i, Just c <- [classOfConstraint k]]
      classes = M.fromList pairs
  forM_ pairs $ \(v, c) ->
    unless (any ((== Just c) . acClassOf cfg) (acCalleeSaved cfg ++ acCallerSaved cfg)) $
      Left (here ++ show v ++ ": float registers are not allocated by this target")
  forM_ pairs $ \(v, c) ->
    unless (M.lookup v classes == Just c) (Left (here ++ show v ++ ": inconsistent register classes"))
  when (length (acScratch cfg) < 2) (Left (here ++ "fewer than two scratch registers"))
  pure classes

buildAllocScanCtx :: AllocConfig -> Liveness -> M.Map VReg RegClass -> AllocScanCtx
buildAllocScanCtx cfg lv classes =
  let instrs = lvInstrs lv
      -- The constraints walk only the reserving instructions (those that
      -- name a physical register) inside the value's interval, grouped by
      -- their reservation set, and stop as soon as a group's whole set is
      -- in: the cost is the number of reserving instructions a range spans,
      -- never the total size of the live sets.
      reserving = [(p, i, r) | (p, i) <- instrs, let r = reservedAt i, not (S.null r)]
      groups = M.toList (M.fromListWith IM.union [(r, IM.singleton p i) | (p, i, r) <- reserving])
   in AllocScanCtx
        { ascCfg = cfg,
          ascLv = lv,
          ascByPos = IM.fromList instrs,
          ascClasses = classes,
          ascGroups = groups,
          -- calls that preserve every allocatable register (the fuel tick's
          -- saving wrapper) do not force a value into the preserved budget
          ascCallPositions = IM.fromAscList [(p, i) | (p, i) <- instrs, not (all callPreserves (siCalls i))],
          ascClobberPositions = IM.fromAscList [(p, i) | (p, i) <- instrs, not (null (siClobbers i))],
          ascColdPositions = IM.fromAscList [(p, i) | (p, i) <- instrs, acColdCall cfg i],
          ascBlockOfPos = IM.fromList [(2 * k, b) | (b, sb) <- zip [0 :: Int ..] (lvBlocks lv), k <- [sbFirst sb .. sbLast sb]],
          ascDepths = loopDepths (lvBlocks lv)
        }

-- how v relates to the instruction at p: live across it, born there,
-- dying there (its last use), or not involved
allocLiveAt :: AllocScanCtx -> Pos -> (IS.IntSet, IS.IntSet)
allocLiveAt ctx p = fromMaybe (IS.empty, IS.empty) (IM.lookup p (lvLive (ascLv ctx)))

allocDefinedAt :: AllocScanCtx -> VReg -> Pos -> Bool
allocDefinedAt ctx v p = maybe False (\i -> v `elem` instrDefs i) (IM.lookup p (ascByPos ctx))

allocUsedAt :: AllocScanCtx -> VReg -> Pos -> Bool
allocUsedAt ctx v p = maybe False (\i -> v `elem` instrUses i) (IM.lookup p (ascByPos ctx))

allocCrosses :: AllocScanCtx -> VReg -> Pos -> Bool
allocCrosses ctx v@(VReg n) p =
  let (inn, out) = allocLiveAt ctx p
   in IS.member n inn && IS.member n out && not (allocDefinedAt ctx v p)

allocEarlyAt :: AllocScanCtx -> Pos -> Bool
allocEarlyAt ctx p = maybe False (acEarlyDef (ascCfg ctx)) (IM.lookup p (ascByPos ctx))

fixedUsesOf :: SInstr -> S.Set Phys
fixedUsesOf i = S.fromList [r | OV _ (Fix r) <- siUses i]

-- Index by position: dropping the entire prefix for every live range
-- was quadratic even for disjoint, short-lived values. Keep precisely
-- the same ascending instruction order and inclusive endpoints.
withinInterval :: Interval -> IM.IntMap a -> [(Pos, a)]
withinInterval iv positions =
  let (_, at, above) = IM.splitLookup (ivStart iv) positions
      suffix = maybe id (\i -> ((ivStart iv, i) :)) at (IM.toAscList above)
   in takeWhile ((<= ivEnd iv) . fst) suffix

crossesCallIn :: AllocScanCtx -> VReg -> Bool
crossesCallIn ctx v = case M.lookup v (lvIntervals (ascLv ctx)) of
  Just iv -> any (\(p, _) -> allocCrosses ctx v p) (withinInterval iv (ascCallPositions ctx))
  Nothing -> False

crossesClobberIn :: AllocScanCtx -> VReg -> Bool
crossesClobberIn ctx v = case M.lookup v (lvIntervals (ascLv ctx)) of
  Just iv -> any (\(p, _) -> allocCrosses ctx v p) (withinInterval iv (ascClobberPositions ctx))
  Nothing -> False

-- The registers v may not take because of the instruction at p.
-- Across it: everything the instruction names.  Born there: what
-- the instruction writes beyond v's own fixed register (its
-- clobbers are destroyed before the definition exists), plus what it
-- reads when the expansion may write early.  Dying
-- there: what the instruction reads implicitly, plus what it writes
-- when the expansion may write early (the fixed registers of its
-- other operands are met by the parallel copy before it, and its
-- clobbers and definitions happen after the reads).
-- A tied definition is written early too: the parallel copy before
-- the instruction puts its use into the destination register at the
-- same moment the fixed operands are staged, so the destination may
-- not be a register the instruction fixes or reads (x86-64's
-- variable shift: the result tied to the value, the count fixed in
-- %rcx; given %rcx, the two copies collided, or, when the value died
-- in %rcx and the result reused it, the count overwrote the value).
forbiddenAt :: AllocScanCtx -> VReg -> Pos -> SInstr -> S.Set Phys
forbiddenAt ctx v p i
  | allocCrosses ctx v p, acColdCall (ascCfg ctx) i = reservedAt i `S.difference` (fixedUsesOf i `S.difference` hardAt i)
  | allocCrosses ctx v p = reservedAt i
  | allocDefinedAt ctx v p && isLiveOut =
      S.fromList
        ( siImplicitDefs i -- not the clobbers: they happen before the definition exists (a call's result is copied out afterwards)
            ++ [r | OV d (Fix r) <- siDefs i, d /= v] ++ [r | OP r <- siDefs i]
            ++ (if allocEarlyAt ctx p || tiedAt then siImplicitUses i ++ [r | OV _ (Fix r) <- siUses i] ++ [r | OP r <- siUses i] else [])
        )
  | allocUsedAt ctx v p =
      S.fromList
        ( siImplicitUses i ++ [r | OP r <- siUses i]
            ++ (if allocEarlyAt ctx p then siImplicitDefs i ++ [r | OV _ (Fix r) <- siDefs i] ++ [r | OP r <- siDefs i] else [])
        )
  | otherwise = S.empty
  where
    VReg n = v
    isLiveOut = IS.member n (snd (allocLiveAt ctx p))
    tiedAt = not (null [() | OV d (Tied _) <- siDefs i, d == v])
    hardAt x = S.fromList (siImplicitDefs x ++ siImplicitUses x ++ siClobbers x ++ [r | OV _ (Fix r) <- siDefs x] ++ [r | OP r <- siDefs x ++ siUses x])

forbiddenRegs :: AllocScanCtx -> VReg -> Interval -> S.Set Phys
forbiddenRegs ctx v iv = S.unions [collect r (withinInterval iv ps) S.empty | (r, ps) <- ascGroups ctx]
  where
    collect _ [] acc = acc
    collect r ((p, i) : rest) acc
      | acc == r = acc
      | otherwise = collect r rest (S.union acc (forbiddenAt ctx v p i))

-- the argument registers of the cold calls v crosses: allowed, but
-- taken last (each costs a store and a load on that cold path)
softRegs :: AllocScanCtx -> VReg -> Interval -> S.Set Phys
softRegs ctx v iv = S.unions [fixedUsesOf i | (p, i) <- withinInterval iv (ascColdPositions ctx), allocCrosses ctx v p]

regPrefs :: AllocScanCtx -> VReg -> Interval -> [Phys]
regPrefs ctx v iv =
  let cfg = ascCfg ctx
      forb = forbiddenRegs ctx v iv
      avoid = softRegs ctx v iv
      callee = filter (\r -> S.notMember r forb && acClassOf cfg r == M.lookup v (ascClasses ctx)) (acCalleeSaved cfg)
      caller = filter (\r -> S.notMember r forb && acClassOf cfg r == M.lookup v (ascClasses ctx)) (acCallerSaved cfg)
      ordered = if crossesCallIn ctx v then callee else if crossesClobberIn ctx v then callee ++ caller else caller ++ callee
   in filter (`S.notMember` avoid) ordered ++ filter (`S.member` avoid) ordered

-- Two values may share a register when their segments (the
-- intervals with their holes, Codegen.Liveness) never overlap, or
-- touch only at an instruction where one dies by a use and the other
-- is born by a non-early, untied definition.
intervalsConflict :: AllocScanCtx -> (VReg, Interval) -> (VReg, Interval) -> Bool
intervalsConflict ctx (u, uiv) (v, viv) = go (ivSegments uiv) (ivSegments viv)
  where
    tiedOtherUses w p = case IM.lookup p (ascByPos ctx) of
      Just i | (k : _) <- [k' | OV d (Tied k') <- siDefs i, d == w] ->
        [x | (j, OV x _) <- zip [0 :: Int ..] (siUses i), j /= k]
      _ -> []
    meets x y p =
      even p && allocUsedAt ctx x p && not (allocDefinedAt ctx x p) && allocDefinedAt ctx y p
        && not (allocEarlyAt ctx p) && x `notElem` tiedOtherUses y p
    go [] _ = False
    go _ [] = False
    go us@((a1, a2) : ur) vs@((b1, b2) : vr)
      | a2 < b1 = go ur vs
      | b2 < a1 = go us vr
      | a2 == b1 && meets u v b1 = go ur vs
      | b2 == a1 && meets v u a1 = go us vr
      | otherwise = True

-- What a spill costs: a store per definition, a load per use, each
-- weighted by the loop depth of its block (8 per level, capped).
intervalCost :: AllocScanCtx -> Interval -> Int
intervalCost ctx iv = sum (map weightAt (ivDefs iv ++ ivUses iv))
  where
    weightAt q = 8 ^ min 4 (maybe 0 (\b -> IM.findWithDefault 0 b (ascDepths ctx)) (IM.lookup q (ascBlockOfPos ctx))) :: Int

scanIntervals :: AllocScanCtx -> [(VReg, Interval)] -> M.Map VReg (Maybe Phys)
scanIntervals ctx = snd . foldl' scan ([], M.empty)
  where
    cfg = ascCfg ctx
    byPos = ascByPos ctx
    scan (active, assign) (v, iv) =
      let start = ivStart iv
          live = [a | a@(_, aiv, _) <- active, ivEnd aiv >= start]
          clash (u, uiv, _) = intervalsConflict ctx (u, uiv) (v, iv)
          busy = [r | a@(_, _, r) <- live, clash a]
          -- a value born in a fixed register or dying into one prefers
          -- that register: the copy around the instruction disappears
          hints = [r | Just i <- [IM.lookup start byPos], OV d (Fix r) <- siDefs i, d == v]
            ++ [r | Just i <- [IM.lookup (ivEnd iv) byPos], OV u (Fix r) <- siUses i, u == v]
          -- C9 stage 2: a value moved from or into one already placed
          -- prefers its register (a loop's next value into the loop
          -- parameter: the back edge's copy disappears)
          moveHints
            | acSpillMoves cfg =
                [r | q <- ivDefs iv, Just i <- [IM.lookup q byPos], Just (d, src, _) <- [plainMove cfg i], d == v, Just (Just r) <- [M.lookup src assign]]
                  ++ [r | q <- ivUses iv, Just i <- [IM.lookup q byPos], Just (d, src, _) <- [plainMove cfg i], src == v, Just (Just r) <- [M.lookup d assign]]
            | otherwise = []
          allowed0 = filter (`notElem` busy) (regPrefs ctx v iv)
          firstHit hs = take 1 (filter (`elem` allowed0) hs)
          -- (never into a cold call's argument register it crosses)
          preferred = firstHit hints ++ take 1 [r | r <- firstHit moveHints, S.notMember r (softRegs ctx v iv)]
          cands
            | acSpillMoves cfg = preferred ++ filter (`notElem` preferred) allowed0
            | otherwise = filter (`elem` hints) allowed0 ++ filter (`notElem` hints) allowed0
       in case cands of
            (r : _) -> (live ++ [(v, iv, r)], M.insert v (Just r) assign)
            [] ->
              -- evict the cheapest active value (by weighted accesses, then
              -- the furthest end) that is the only one in the new value's
              -- way in a register it may take, when it is cheaper than the
              -- new one; else spill the new one
              let allowed = S.fromList (regPrefs ctx v iv)
                  holders r = [a | a@(_, _, r') <- live, r' == r, clash a]
                  victims = [a | r <- S.toList allowed, [a@(_, aiv, _)] <- [holders r], intervalCost ctx aiv < intervalCost ctx iv]
               in case sortOn (\(_, aiv, _) -> (intervalCost ctx aiv, negate (ivEnd aiv))) victims of
                    ((u, _, r) : _) ->
                      ([a | a@(u', _, _) <- live, u' /= u] ++ [(v, iv, r)], M.insert u Nothing (M.insert v (Just r) assign))
                    [] -> (live, M.insert v Nothing assign)

-- slots: shared when the ranges do not overlap and the objects agree
-- (size, alignment, managed status; never an escaping one); per
-- kind, the free slot that was released earliest is taken first
assignSpillSlots :: AllocConfig -> [(VReg, Interval)] -> ([FrameObj], M.Map VReg FrameRef)
assignSpillSlots cfg spilled =
  let (slotObjs, _, homes) = foldl' slotStep ([], M.empty, M.empty) spilled
   in (slotObjs, homes)
  where
    slotStep (slots, queues, homes) (v, iv) =
      let want = acSlot cfg 0 v
          key = slotKindOf want
          queue = M.findWithDefault M.empty key queues
       in case M.lookupMin queue of
            Just ((lastEnd, n), o) | lastEnd <= ivStart iv, not (foEscapes o) ->
              let queue' = M.insert (ivEnd iv, n) o (M.delete (lastEnd, n) queue)
               in (slots, M.insert key queue' queues, M.insert v (foRef o) homes)
            _ ->
              let n = length slots
                  o = (acSlot cfg n v) {foRef = FrameRef n, foKind = SpillSlot n}
               in (slots ++ [o], M.insert key (M.insert (ivEnd iv, n) o queue) queues, M.insert v (foRef o) homes)

slotKindOf :: FrameObj -> (Int, Int, Bool, Bool)
slotKindOf o = (foSize o, foAlign o, foManaged o, foEscapes o)

-- the values a cold call's argument staging would overwrite: crossing
-- it in one of its fixed argument registers (and not that register's own
-- argument), saved to a slot before the staging and reloaded after
planColdCallSaves :: AllocScanCtx -> (VReg -> Maybe Loc) -> Int -> ([FrameObj], Pos -> [(Phys, FrameRef)])
planColdCallSaves ctx locOf base = ([o | (_, _, o) <- extraSlots], saveSlotsAt)
  where
    cfg = ascCfg ctx
    savers p i =
      [ (v, r) | let (inn, out) = allocLiveAt ctx p, n <- IS.toList (IS.intersection inn out), let v = VReg n,
        not (allocDefinedAt ctx v p), Just (InReg r) <- [locOf v], S.member r (fixedUsesOf i),
        null [() | OV u (Fix r') <- siUses i, u == v, r' == r] ]
    saverMap = IM.fromList [(p, s) | (p, i) <- IM.toList (ascColdPositions ctx), let s = savers p i, not (null s)]
    kindOfV v = slotKindOf (acSlot cfg 0 v)
    -- every cold call's saves are local to it: one set of slots per kind serves all
    extraNeed = M.unionsWith max [M.fromListWith (+) [(kindOfV v, 1 :: Int) | (v, _) <- s] | s <- IM.elems saverMap]
    extraSlots =
      let firstOf k = case [v | s <- IM.elems saverMap, (v, _) <- s, kindOfV v == k] of
            (v : _) -> v
            [] -> error "allocate: missing saver value"
          mk (n, (k, j)) = (k, j, (acSlot cfg n (firstOf k)) {foRef = FrameRef n, foKind = SpillSlot n})
       in map mk (zip [base ..] [(k, j) | (k, c) <- M.toList extraNeed, j <- [0 .. c - 1]])
    saveSlotsAt p = case IM.lookup p saverMap of
      Nothing -> []
      Just s ->
        let assign _ [] = []
            assign used ((v, r) : rest) =
              let k = kindOfV v
                  j = M.findWithDefault 0 k used
                  o = case [obj | (k', j', obj) <- extraSlots, k' == k, j' == j] of
                    (obj : _) -> obj
                    [] -> error "allocate: missing extra spill slot"
               in (r, foRef o) : assign (M.insert k (j + 1) used) rest
         in assign M.empty s

-- the rewrite, labels kept in place
rewriteStream :: AllocConfig -> String -> (VReg -> Maybe Loc) -> (Pos -> [(Phys, FrameRef)]) -> [Item] -> Either String [Item]
rewriteStream cfg here locOf saveSlotsAt stream = do
  body0 <- walk 0 stream
  pure (if acSpillMoves cfg then forwardStores body0 else body0)
  where
    walk _ [] = pure []
    walk p (ILabel l : rest) = (ILabel l :) <$> walk p rest
    walk p (I i : rest) = do
      items <- rewrite cfg here locOf p i
      let saves = saveSlotsAt p
          before = [I ((acStore cfg r ref) {siAllocation = Just SpillStore}) | (r, ref) <- saves]
          after = [I ((acLoad cfg r ref) {siAllocation = Just Reload}) | (r, ref) <- saves]
      ((before ++ items ++ after) ++) <$> walk (p + 2 :: Int) rest
