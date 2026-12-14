{-# LANGUAGE LambdaCase #-}

-- Codegen.SolJit: shared register allocation and in-memory A64 / x86-64
-- machine code generation for the SolJitIR profile (Phase 5: J4).
--
-- Reuses `Codegen.IR`, `Codegen.ValueLiveness`, and `Compiler.Encoding.A64`.
-- Compiles a verified `SolJitIR` `Program` (driver + local helpers) directly
-- into executable machine code bytes for `hj_alloc`.
module Codegen.SolJit
  ( SolTarget (..),
    assembleSolProgram,
    assembleSolA64,
    assembleSolX64,
    AllocResult (..),
    Loc (..),
    allocSolFn,
  ) where

import Codegen.Eval (solFuelOverflow, solFuelPoison, solFuelTrap)
import qualified Codegen.IR as IR
import Codegen.ValueLiveness (liveIns, liveOut)
import qualified Compiler.Encoding.A64 as E
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.Int (Int32, Int64)
import Data.List (foldl', nub)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Word (Word32, Word64, Word8)

data SolTarget = SolA64 | SolX64 deriving (Eq, Ord, Show)

assembleSolProgram :: SolTarget -> IR.Name -> IR.Program -> Either String [Word8]
assembleSolProgram SolA64 = assembleSolA64
assembleSolProgram SolX64 = assembleSolX64

-- ===========================================================================
-- Shared SSA Liveness & Register Allocation (uses Codegen.ValueLiveness)
-- ===========================================================================

data RegClass = CGPR | CFPR deriving (Eq, Ord, Show)

data Loc = Reg !Int | Spill !Int deriving (Eq, Ord, Show)

data RegPool = RegPool
  { rpCallerGPR :: [Int],
    rpCalleeGPR :: [Int],
    rpCallerFPR :: [Int],
    rpCalleeFPR :: [Int],
    rpArgGPR :: [Int],
    rpArgFPR :: [Int]
  }

a64Pool :: RegPool
a64Pool =
  RegPool
    { rpCallerGPR = [0, 1, 2, 3, 4, 5, 6, 7, 13, 14, 15], -- x9,x10,x11,x12 scratch; x16..x18 platform; x19 fuel
      rpCalleeGPR = [20, 21, 22, 23, 24, 25, 26, 27, 28],
      rpCallerFPR = [0, 1, 2, 3, 4, 5, 6, 7, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31], -- d16,d17 scratch
      rpCalleeFPR = [8, 9, 10, 11, 12, 13, 14, 15],
      rpArgGPR = [0, 1, 2, 3, 4, 5, 6, 7],
      rpArgFPR = [0, 1, 2, 3, 4, 5, 6, 7]
    }

x64Pool :: RegPool
x64Pool =
  RegPool
    { -- 0=rax 1=rcx 2=rdx 3=rbx(fuel) 4=rsp 5=rbp 6=rsi 7=rdi 8..9=r8..r9 10..11=scratch 12..15=callee
      rpCallerGPR = [0, 1, 2, 6, 7, 8, 9],
      rpCalleeGPR = [12, 13, 14, 15],
      rpCallerFPR = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13], -- xmm14,xmm15 scratch
      rpCalleeFPR = [], -- SysV AMD64 has no callee-saved XMM registers
      rpArgGPR = [7, 6, 2, 1, 8, 9], -- rdi, rsi, rdx, rcx, r8, r9
      rpArgFPR = [0, 1, 2, 3, 4, 5, 6, 7]
    }

data AllocResult = AllocResult
  { arLoc :: M.Map IR.VId Loc,
    arTy :: M.Map IR.VId IR.Ty,
    arSavedGPR :: [Int],
    arSavedFPR :: [Int],
    arSpills :: Int,
    arHasCall :: Bool
  }
  deriving (Eq, Show)

regClassOf :: IR.Ty -> RegClass
regClassOf IR.TF64 = CFPR
regClassOf _ = CGPR

findEntryBlock :: IR.Fn -> [IR.Block] -> IR.Block
findEntryBlock fn blocks = case [b | b <- blocks, IR.bId b == IR.fnEntry fn] of
  b : _ -> b
  [] -> error ("SolJit: missing entry block in " ++ IR.fnName fn)

firstFreeSpill :: S.Set Loc -> Int
firstFreeSpill usedLocs = go 0
  where
    go k
      | S.notMember (Spill k) usedLocs = k
      | otherwise = go (k + 1)

allocSolFn :: RegPool -> Bool -> IR.Fn -> AllocResult
allocSolFn pool isExtern fn =
  let blocks = IR.fnBlocks fn
      lIns = liveIns (const True) blocks
      tyMap = M.fromList [(v, t) | b <- blocks, (v, t) <- IR.blockDefs b]
      hasCall = any (any (\case IR.Instr _ (IR.OCall _ _) -> True; _ -> False) . IR.bInstrs) blocks

      -- Build interference graph and live-across-call set via backward scan
      addEdge g u v
        | u == v = g
        | otherwise = M.insertWith S.union u (S.singleton v) (M.insertWith S.union v (S.singleton u) g)
      addClique g vs = foldl' (\acc (u, v) -> addEdge acc u v) g [(u, v) | u <- vs, v <- vs, u < v]

      scanBlock (interf0, cross0) b =
        let out0 = liveOut lIns b
            liveTerm = S.union out0 (S.fromList (IR.termUses (IR.bTerm b)))
            step (IR.Instr mDef op) (live, interf, cross) =
              let liveAfterDef = maybe live (\(d, _) -> S.delete d live) mDef
                  interf1 = case mDef of
                    Nothing -> interf
                    Just (d, _) -> foldl' (\g u -> addEdge g d u) interf (S.toList liveAfterDef)
                  cross1 = case op of
                    IR.OCall _ _ -> S.union cross liveAfterDef
                    _ -> cross
                  liveBefore = S.union liveAfterDef (S.fromList (IR.opUses op))
               in (liveBefore, interf1, cross1)
            (liveEntry, interf1, cross1) = foldr step (liveTerm, interf0, cross0) (IR.bInstrs b)
            pvs = map fst (IR.bParams b)
            interf2 = addClique interf1 (nub (pvs ++ S.toList liveEntry))
         in (interf2, cross1)

      (interfGraph, liveAcrossCall) = foldl' scanBlock (M.empty, S.empty) blocks

      -- Entry param hints (prefer incoming ABI regs when not live across call)
      entryBlock = findEntryBlock fn blocks
      entryParams = if isExtern then drop 1 (IR.bParams entryBlock) else IR.bParams entryBlock
      hints =
        if isExtern
          then M.empty
          else M.fromList (assignArgHints (rpArgGPR pool) (rpArgFPR pool) entryParams)
      assignArgHints _ _ [] = []
      assignArgHints gs fs ((v, t) : rest) = case (regClassOf t, gs, fs) of
        (CGPR, g : gs', _) -> (v, g) : assignArgHints gs' fs rest
        (CFPR, _, f : fs') -> (v, f) : assignArgHints gs fs' rest
        _ -> assignArgHints gs fs rest

      -- All VIds to allocate (skip extern param 0 = fuel*)
      skipV = if isExtern then S.fromList (take 1 (map fst (IR.bParams entryBlock))) else S.empty
      allVIds = [v | b <- blocks, (v, _) <- IR.blockDefs b, S.notMember v skipV]

      -- Greedy coloring with spill-slot reuse
      colorOne (locMap, maxSpill) v =
        let ty = M.findWithDefault (IR.TRaw IR.W64) v tyMap
            cls = regClassOf ty
            crosses = S.member v liveAcrossCall
            nbrs = S.toList (M.findWithDefault S.empty v interfGraph)
            usedLocs = S.fromList [loc | u <- nbrs, Just loc <- [M.lookup u locMap], regClassOf (M.findWithDefault (IR.TRaw IR.W64) u tyMap) == cls || isSpill loc]
            isSpill (Spill _) = True
            isSpill _ = False
            candidates = case (cls, crosses) of
              (CGPR, True) -> rpCalleeGPR pool
              (CGPR, False) ->
                let base = rpCallerGPR pool ++ rpCalleeGPR pool
                 in case M.lookup v hints of
                      Just h | h `elem` base -> h : filter (/= h) base
                      _ -> base
              (CFPR, True) -> rpCalleeFPR pool
              (CFPR, False) ->
                let base = rpCallerFPR pool ++ rpCalleeFPR pool
                 in case M.lookup v hints of
                      Just h | h `elem` base -> h : filter (/= h) base
                      _ -> base
            freeRegs = [r | r <- candidates, S.notMember (Reg r) usedLocs]
         in case freeRegs of
              r : _ -> (M.insert v (Reg r) locMap, maxSpill)
              [] ->
                let s = firstFreeSpill usedLocs
                 in (M.insert v (Spill s) locMap, max maxSpill (s + 1))

      (finalLocs, numSpills) = foldl' colorOne (M.empty, 0) allVIds
      usedGPRs = S.fromList [r | (v, Reg r) <- M.toList finalLocs, regClassOf (tyMap M.! v) == CGPR]
      usedFPRs = S.fromList [r | (v, Reg r) <- M.toList finalLocs, regClassOf (tyMap M.! v) == CFPR]
      savedGPR = [r | r <- rpCalleeGPR pool, S.member r usedGPRs]
      savedFPR = [r | r <- rpCalleeFPR pool, S.member r usedFPRs]
   in AllocResult finalLocs tyMap savedGPR savedFPR numSpills hasCall

-- Parallel move scheduler: resolves [(dst, src)] into sequential moves
-- using `tmp` to break cycles.
resolveParallelMoves :: Eq a => a -> [(a, a)] -> [(a, a)]
resolveParallelMoves tmp moves0 = go [(d, s) | (d, s) <- moves0, d /= s]
  where
    go [] = []
    go ms@((d, s) : rest) =
      let srcs = map snd ms
       in case break (\(d', _) -> d' `notElem` srcs) ms of
            (before, m : after) -> m : go (before ++ after)
            (_, []) ->
              -- Pure cycle: break by saving first dst into tmp
              (tmp, d) : go ((d, s) : [(d', if s' == d then tmp else s') | (d', s') <- rest])

-- ===========================================================================
-- AArch64 (A64) In-Memory Code Generator (reuses Compiler.Encoding.A64)
-- ===========================================================================

data A64Branch = AB | ABL | ABCnd E.Cond | ACbz Int | ACbnz Int

data A64Frag = A64Frag [E.Insn] [(Int, String, A64Branch)]

a64Insns :: [E.Insn] -> A64Frag
a64Insns is = A64Frag is []

a64Cat :: [A64Frag] -> A64Frag
a64Cat = foldl' cat (A64Frag [] [])
  where
    cat (A64Frag is1 fx1) (A64Frag is2 fx2) =
      let off = length is1
       in A64Frag (is1 ++ is2) (fx1 ++ [(o + off, l, b) | (o, l, b) <- fx2])

-- Store pval into [x19] only if [x19] > solFuelOverflow. Clobbers x9, x10.
a64PoisonIfClear :: Int64 -> [E.Insn]
a64PoisonIfClear pval =
  let loadLim = E.movImm64 10 solFuelOverflow
      loadVal = E.movImm64 10 pval
      skip = length loadVal + 2
   in [E.LdrXImm12 9 19 0]
        ++ loadLim
        ++ [E.CmpXReg 9 10, E.BCndX E.Le skip]
        ++ loadVal
        ++ [E.StrXImm12 10 19 0]

assembleSolA64 :: IR.Name -> IR.Program -> Either String [Word8]
assembleSolA64 driverName prog = do
  drvFn <- maybe (Left ("SolJit A64: missing driver " ++ driverName)) Right (M.lookup driverName prog)
  let otherFns = [f | (n, f) <- M.toList prog, n /= driverName]
      orderedFns = (True, drvFn) : [(False, f) | f <- otherFns]
      laid = concatMap (uncurry emitFnA64) orderedFns
      offs = scanl (\acc (A64Frag is _, _) -> acc + length is) 0 laid
      labels = M.fromList [(l, o) | ((_, Just l), o) <- zip laid offs]
  words32 <- concat <$> mapM (patchFrag labels) (zip offs (map fst laid))
  pure (concatMap E.insnBytes words32)
  where
    patchFrag labels (base, A64Frag is fx) =
      let fxm = M.fromList [(wo, (l, b)) | (wo, l, b) <- fx]
       in mapM
            ( \(wo, i) -> case M.lookup wo fxm of
                Nothing -> E.encode i
                Just (l, kind) -> case M.lookup l labels of
                  Nothing -> Left ("SolJit A64: unknown label " ++ l)
                  Just t ->
                    let d = t - (base + wo)
                     in E.encode $ case kind of
                          AB -> E.BX d
                          ABL -> E.BL d
                          ABCnd c -> E.BCndX c d
                          ACbz r -> E.CbzX r d
                          ACbnz r -> E.CbnzX r d
            )
            (zip [0 ..] is)

emitFnA64 :: Bool -> IR.Fn -> [(A64Frag, Maybe String)]
emitFnA64 isExtern fn =
  let ar = allocSolFn a64Pool isExtern fn
      blocks = IR.fnBlocks fn
      fnLbl = IR.fnName fn
      blkLbl (IR.BId i) = fnLbl ++ ".b" ++ show i
      entryBlock = findEntryBlock fn blocks
      entryParams = if isExtern then drop 1 (IR.bParams entryBlock) else IR.bParams entryBlock
      blockParamsMap = M.fromList [(IR.bId b, IR.bParams b) | b <- blocks]

      -- Stack layout:
      --   [sp + 8*0 .. 8*(spills-1)] : spill slots
      --   [sp + 8*savedBase ..]      : saved FPRs, saved GPRs, (x19 if extern), (x29, x30 if needsFP)
      savedGPRs = if isExtern then 19 : arSavedGPR ar else arSavedGPR ar
      savedFPRs = arSavedFPR ar
      -- Check if internal fn has >8 GPR or >8 FP args (needs stack arg area)
      (inGprPs, inFprPs) = partitionParams entryParams
      hasStackArgs = not isExtern && (length inGprPs > 8 || length inFprPs > 8)
      needsFP = isExtern || arHasCall ar || hasStackArgs
      fpWords = if needsFP then 2 else 0
      nSpills = arSpills ar
      totalWords = nSpills + length savedFPRs + length savedGPRs + fpWords
      frameBytes = ((totalWords * 8 + 15) `div` 16) * 16
      -- Word offsets from sp:
      fprOff idx = nSpills + idx
      gprOff idx = nSpills + length savedFPRs + idx
      fpOff = nSpills + length savedFPRs + length savedGPRs

      locOf v = M.findWithDefault (error ("SolJit A64: unallocated " ++ show v)) v (arLoc ar)
      tyOf v = M.findWithDefault (IR.TRaw IR.W64) v (arTy ar)

      loadGpr scratch v = case locOf v of
        Reg r -> (r, [])
        Spill s -> (scratch, [E.LdrXImm12 scratch 31 s])

      storeGpr v r = case locOf v of
        Reg d -> [E.OrrXReg d 31 r | d /= r]
        Spill s -> [E.StrXImm12 r 31 s]

      dstGpr scratch v = case locOf v of
        Reg d -> (d, [])
        Spill s -> (scratch, [E.StrXImm12 scratch 31 s])

      loadFpr scratch v = case locOf v of
        Reg r -> (r, [])
        Spill s -> (scratch, [E.LdrDImm12 scratch 31 s])

      dstFpr scratch v = case locOf v of
        Reg d -> (d, [])
        Spill s -> (scratch, [E.StrDImm12 scratch 31 s])

      moveGprLoc (dst, src) = case (dst, src) of
        (Reg d, Reg s) -> [E.OrrXReg d 31 s | d /= s]
        (Reg d, Spill s) -> [E.LdrXImm12 d 31 s]
        (Spill d, Reg s) -> [E.StrXImm12 s 31 d]
        (Spill d, Spill s) -> if d == s then [] else [E.LdrXImm12 10 31 s, E.StrXImm12 10 31 d]

      moveFprLoc (dst, src) = case (dst, src) of
        (Reg d, Reg s) -> [E.FmovDD d s | d /= s]
        (Reg d, Spill s) -> [E.LdrDImm12 d 31 s]
        (Spill d, Reg s) -> [E.StrDImm12 s 31 d]
        (Spill d, Spill s) -> if d == s then [] else [E.LdrDImm12 17 31 s, E.StrDImm12 17 31 d]

      emitEdgeMoves target args =
        let params = M.findWithDefault [] target blockParamsMap
            gprMoves = [(locOf p, locOf a) | ((p, t), a) <- zip params args, regClassOf t == CGPR]
            fprMoves = [(locOf p, locOf a) | ((p, t), a) <- zip params args, regClassOf t == CFPR]
         in concatMap moveGprLoc (resolveParallelMoves (Reg 9) gprMoves)
              ++ concatMap moveFprLoc (resolveParallelMoves (Reg 16) fprMoves)

      prologueInsns =
        let subSp = [E.SubXImm12 31 31 frameBytes | frameBytes > 0]
            saveFP = if needsFP then [E.StrXImm12 29 31 fpOff, E.StrXImm12 30 31 (fpOff + 1), E.AddXImm12 29 31 (fpOff * 8)] else []
            saveG = [E.StrXImm12 r 31 (gprOff i) | (i, r) <- zip [0 ..] savedGPRs]
            saveF = [E.StrDImm12 r 31 (fprOff i) | (i, r) <- zip [0 ..] savedFPRs]
            -- Move incoming arguments into allocated parameter locations
            moveArgs =
              if isExtern
                then
                  -- x0 -> x19 (fuel*); x1..x4 -> params (x_i -> GPR or fmov d_dest, x_i)
                  let gMoves = [(locOf v, Reg i) | (i, (v, t)) <- zip [1 ..] entryParams, regClassOf t == CGPR]
                      fMoves = [(locOf v, i) | (i, (v, t)) <- zip [1 ..] entryParams, regClassOf t == CFPR]
                      -- Move FP params out of x_i first (into d_dest or spill) before GPR parallel moves clobber x_i!
                      emitF (Reg d, xi) = [E.FmovDX d xi]
                      emitF (Spill s, xi) = [E.StrXImm12 xi 31 s]
                   in [E.OrrXReg 19 31 0]
                        ++ concatMap emitF fMoves
                        ++ concatMap moveGprLoc (resolveParallelMoves (Reg 9) gMoves)
                else
                  let gRegMoves = [(locOf v, Reg r) | (r, (v, _)) <- zip [0 .. 7] inGprPs]
                      fRegMoves = [(locOf v, Reg r) | (r, (v, _)) <- zip [0 .. 7] inFprPs]
                      gStackLoads =
                        concat
                          [ case locOf v of
                              Reg d -> [E.LdrXImm12 d 31 (frameBytes `div` 8 + k)]
                              Spill s -> [E.LdrXImm12 9 31 (frameBytes `div` 8 + k), E.StrXImm12 9 31 s]
                          | (k, (v, _)) <- zip [0 ..] (drop 8 inGprPs)
                          ]
                      nGStack = max 0 (length inGprPs - 8)
                      fStackLoads =
                        concat
                          [ case locOf v of
                              Reg d -> [E.LdrDImm12 d 31 (frameBytes `div` 8 + nGStack + k)]
                              Spill s -> [E.LdrDImm12 16 31 (frameBytes `div` 8 + nGStack + k), E.StrDImm12 16 31 s]
                          | (k, (v, _)) <- zip [0 ..] (drop 8 inFprPs)
                          ]
                   in concatMap moveGprLoc (resolveParallelMoves (Reg 9) gRegMoves)
                        ++ concatMap moveFprLoc (resolveParallelMoves (Reg 16) fRegMoves)
                        ++ gStackLoads
                        ++ fStackLoads
         in subSp ++ saveFP ++ saveG ++ saveF ++ moveArgs

      epilogueInsns =
        let restF = [E.LdrDImm12 r 31 (fprOff i) | (i, r) <- zip [0 ..] savedFPRs]
            restG = [E.LdrXImm12 r 31 (gprOff i) | (i, r) <- zip [0 ..] savedGPRs]
            restFP = if needsFP then [E.LdrXImm12 29 31 fpOff, E.LdrXImm12 30 31 (fpOff + 1)] else []
            addSp = [E.AddXImm12 31 31 frameBytes | frameBytes > 0]
         in restF ++ restG ++ restFP ++ addSp ++ [E.RetX]

      icc = \case IR.Lt -> E.Lt; IR.Le -> E.Le; IR.Gt -> E.Gt; IR.Ge -> E.Ge; IR.Eq -> E.Eq; IR.Ne -> E.Ne
      fcc = \case IR.Lt -> E.Mi; IR.Le -> E.Ls; IR.Gt -> E.Gt; IR.Ge -> E.Ge; IR.Eq -> E.Eq; IR.Ne -> E.Ne
      ovf = a64PoisonIfClear solFuelOverflow

      emitInstr (IR.Instr mDef op) = case (mDef, op) of
        (Just (v, _), IR.OConstRaw64 n) ->
          let (d, post) = dstGpr 9 v
           in a64Insns (E.movImm64 d n ++ post)
        (Just (v, _), IR.OConstF64 w) ->
          let (d, post) = dstFpr 16 v
           in a64Insns (E.movImm64 9 (fromIntegral w) ++ [E.FmovDX d 9] ++ post)
        (Just (v, _), IR.OSolArith aop a b) ->
          let (ra, preA) = loadGpr 11 a
              (rb, preB) = loadGpr 12 b
              (d, post) = dstGpr 11 v
              body = case aop of
                IR.Add -> [E.AddSXRegX d ra rb, E.BCndX E.Vc (length ovf + 1)] ++ ovf
                IR.Sub -> [E.SubSXRegX d ra rb, E.BCndX E.Vc (length ovf + 1)] ++ ovf
                IR.Mul ->
                  -- Compute into x11 first if d aliases ra or rb
                  [ E.MulX 11 ra rb,
                    E.SMulHX 9 ra rb,
                    E.SBfmX 10 11 63 63,
                    E.CmpXReg 9 10,
                    E.BCndX E.Eq (length ovf + 1)
                  ]
                    ++ ovf
                    ++ [E.OrrXReg d 31 11 | d /= 11]
                IR.Div ->
                  let pZero = a64PoisonIfClear solFuelPoison
                      -- Move ra -> x11, rb -> x12 so d never clobbers inputs
                      prep = [E.OrrXReg 11 31 ra | ra /= 11] ++ [E.OrrXReg 12 31 rb | rb /= 12]
                      divBody =
                        [ E.SDivX 9 11 12,
                          E.MSubX 10 9 12 11, -- rem = x11 - q * x12
                          E.CbzX 10 4,
                          E.EorXReg 10 10 12,
                          E.TbzX 10 63 2,
                          E.SubXImm12 9 9 1,
                          E.OrrXReg d 31 9
                        ]
                      nDiv = length divBody
                      nOvf = length ovf
                      neg1Block =
                        [ E.CmnXImm 12 1,
                          E.BCndX E.Ne (5 + nOvf),
                          E.SubSXRegX 9 31 11,
                          E.OrrXReg d 31 9,
                          E.BCndX E.Vc (2 + nOvf + nDiv)
                        ]
                          ++ ovf
                          ++ [E.BX (1 + nDiv)]
                      skipZero = length pZero + 3
                   in prep
                        ++ [E.CbnzX 12 skipZero]
                        ++ pZero
                        ++ [E.MovZ d 0 0, E.BX (1 + length neg1Block + nDiv)]
                        ++ neg1Block
                        ++ divBody
           in a64Insns (preA ++ preB ++ body ++ post)
        (Just (v, _), IR.OSolArithU aop a b) ->
          let (ra, preA) = loadGpr 11 a
              (rb, preB) = loadGpr 12 b
              (d, post) = dstGpr 11 v
              body = case aop of
                IR.Add -> [E.AddXRegX d ra rb]
                IR.Sub -> [E.SubXRegX d ra rb]
                IR.Mul -> [E.MulX d ra rb]
                IR.Div ->
                  [ E.OrrXReg 11 31 ra | ra /= 11 ]
                    ++ [ E.OrrXReg 12 31 rb | rb /= 12 ]
                    ++ [ E.SDivX 9 11 12,
                         E.MSubX 10 9 12 11,
                         E.CbzX 10 4,
                         E.EorXReg 10 10 12,
                         E.TbzX 10 63 2,
                         E.SubXImm12 9 9 1,
                         E.OrrXReg d 31 9
                       ]
           in a64Insns (preA ++ preB ++ body ++ post)
        (Just (v, _), IR.ORawCmp cc a b) ->
          let (ra, preA) = loadGpr 11 a
              (rb, preB) = loadGpr 12 b
              (d, post) = dstGpr 11 v
           in a64Insns (preA ++ preB ++ [E.CmpXReg ra rb, E.CSetX d (icc cc)] ++ post)
        (Just (v, _), IR.OF64Bin fop a b) ->
          let (da, preA) = loadFpr 16 a
              (db, preB) = loadFpr 17 b
              (dd, post) = dstFpr 16 v
              insn = case fop of
                IR.FAdd -> E.FAddD dd da db
                IR.FSub -> E.FSubD dd da db
                IR.FMul -> E.FMulD dd da db
                IR.FDiv -> E.FDivD dd da db
                IR.FSqrt -> E.FSqrtD dd da
           in a64Insns (preA ++ preB ++ [insn] ++ post)
        (Just (v, _), IR.OF64Unary uop a) ->
          let (da, preA) = loadFpr 16 a
              (dd, post) = dstFpr 16 v
              insn = case uop of
                IR.FUSqrt -> E.FSqrtD dd da
                IR.FUFloor -> E.FRintMD dd da
                IR.FURint -> E.FRintND dd da
           in a64Insns (preA ++ [insn] ++ post)
        (Just (v, _), IR.OF64Cmp cc a b) ->
          let (da, preA) = loadFpr 16 a
              (db, preB) = loadFpr 17 b
              (d, post) = dstGpr 11 v
           in a64Insns (preA ++ preB ++ [E.FCmpD da db, E.CSetX d (fcc cc)] ++ post)
        (Just (v, _), IR.OF64FromRaw64 a) ->
          let (ra, preA) = loadGpr 11 a
              (dd, post) = dstFpr 16 v
           in a64Insns (preA ++ [E.ScvtfXD dd ra] ++ post)
        (Just (v, _), IR.ORaw64FromF64 a) ->
          let (da, preA) = loadFpr 16 a
              (d, post) = dstGpr 11 v
           in a64Insns (preA ++ [E.FcvtzsXD d da] ++ post)
        (Just (v, _), IR.ORaw64OfPred a) ->
          a64Insns (moveGprLoc (locOf v, locOf a))
        (Just (v, _), IR.OPredOfRaw64 a) ->
          let (ra, preA) = loadGpr 11 a
              (d, post) = dstGpr 11 v
           in a64Insns (preA ++ [E.CmpXReg ra 31, E.CSetX d E.Ne] ++ post)
        (Just (v, _), IR.ONot a) ->
          let (ra, preA) = loadGpr 11 a
              (d, post) = dstGpr 11 v
           in a64Insns (preA ++ [E.CmpXReg ra 31, E.CSetX d E.Eq] ++ post)
        (Just (v, _), IR.OLoadIdx t base idx) ->
          let (rBase, preB) = loadGpr 11 base
              (rIdx, preI) = loadGpr 12 idx
           in case t of
                IR.TF64 ->
                  let (dd, post) = dstFpr 16 v
                   in a64Insns (preB ++ preI ++ [E.LdrDScale3 dd rBase rIdx] ++ post)
                _ ->
                  let (d, post) = dstGpr 11 v
                   in a64Insns (preB ++ preI ++ [E.LdrXScale3 d rBase rIdx] ++ post)
        (Nothing, IR.OStoreIdx t base idx val) ->
          let (rBase, preB) = loadGpr 11 base
              (rIdx, preI) = loadGpr 12 idx
           in case t of
                IR.TF64 ->
                  let (dVal, preV) = loadFpr 16 val
                   in a64Insns (preB ++ preI ++ preV ++ [E.StrDRegScale3 dVal rBase rIdx])
                _ ->
                  let (rVal, preV) = loadGpr 9 val
                   in a64Insns (preB ++ preI ++ preV ++ [E.StrXRegScale3 rVal rBase rIdx])
        (Nothing, IR.OSolFuelTick) ->
          a64Insns [E.LdrXImm12 9 19 0, E.SubXImm12 9 9 1, E.StrXImm12 9 19 0]
        (Nothing, IR.OSolTrap) ->
          a64Insns (a64PoisonIfClear solFuelTrap)
        (Just (v, retTy), IR.OCall callee args) ->
          let typedArgs = zip args (IR.calleeParams callee)
              (gArgs, fArgs) = partitionParams typedArgs
              gRegMoves = [(Reg r, locOf a) | (r, (a, _)) <- zip [0 .. 7] gArgs]
              fRegMoves = [(Reg r, locOf a) | (r, (a, _)) <- zip [0 .. 7] fArgs]
              gStack = drop 8 gArgs
              fStack = drop 8 fArgs
              nStack = length gStack + length fStack
              stackBytes = ((nStack * 8 + 15) `div` 16) * 16
              pushStack =
                if stackBytes == 0
                  then []
                  else
                    [E.SubXImm12 31 31 stackBytes]
                      ++ concat
                        [ case locOf a of
                            Reg r -> [E.StrXImm12 r 31 k]
                            Spill s -> [E.LdrXImm12 9 31 (s + stackBytes `div` 8), E.StrXImm12 9 31 k]
                        | (k, (a, _)) <- zip [0 ..] gStack
                        ]
                      ++ concat
                        [ case locOf a of
                            Reg r -> [E.StrDImm12 r 31 (length gStack + k)]
                            Spill s -> [E.LdrDImm12 16 31 (s + stackBytes `div` 8), E.StrDImm12 16 31 (length gStack + k)]
                        | (k, (a, _)) <- zip [0 ..] fStack
                        ]
              -- Adjust spill offsets if stackBytes > 0 when loading register args!
              adjLoc (Spill s) = Spill (s + stackBytes `div` 8)
              adjLoc r = r
              gRegMoves' = [(d, adjLoc s) | (d, s) <- gRegMoves]
              fRegMoves' = [(d, adjLoc s) | (d, s) <- fRegMoves]
              popStack = [E.AddXImm12 31 31 stackBytes | stackBytes > 0]
              preCall =
                pushStack
                  ++ concatMap moveGprLoc (resolveParallelMoves (Reg 9) gRegMoves')
                  ++ concatMap moveFprLoc (resolveParallelMoves (Reg 16) fRegMoves')
              postCall =
                popStack
                  ++ case regClassOf retTy of
                    CFPR -> moveFprLoc (locOf v, Reg 0)
                    CGPR -> moveGprLoc (locOf v, Reg 0)
           in a64Cat
                [ a64Insns preCall,
                  A64Frag [E.BL 0] [(0, IR.calleeName callee, ABL)],
                  a64Insns postCall
                ]
        _ -> error ("SolJit A64: unsupported instruction " ++ show op)

      emitTerm nextBid = \case
        IR.TRet v ->
          let retMove = case (isExtern, regClassOf (IR.fnResult fn)) of
                (True, CFPR) -> case locOf v of
                  Reg d -> [E.FmovXD 0 d]
                  Spill s -> [E.LdrXImm12 0 31 s]
                (False, CFPR) -> moveFprLoc (Reg 0, locOf v)
                (_, CGPR) -> moveGprLoc (Reg 0, locOf v)
           in a64Insns (retMove ++ epilogueInsns)
        IR.TBr t as ->
          let moves = emitEdgeMoves t as
              jmp = if Just t == nextBid then a64Insns [] else A64Frag [E.BX 0] [(0, blkLbl t, AB)]
           in a64Cat [a64Insns moves, jmp]
        IR.TCondBr p t as e bs ->
          let (rp, preP) = loadGpr 11 p
           in if null as && null bs
                then
                  if Just e == nextBid
                    then a64Cat [a64Insns preP, A64Frag [E.CbnzX rp 0] [(0, blkLbl t, ACbnz rp)]]
                    else
                      if Just t == nextBid
                        then a64Cat [a64Insns preP, A64Frag [E.CbzX rp 0] [(0, blkLbl e, ACbz rp)]]
                        else
                          a64Cat
                            [ a64Insns preP,
                              A64Frag [E.CbnzX rp 0, E.BX 0] [(0, blkLbl t, ACbnz rp), (1, blkLbl e, AB)]
                            ]
                else
                  let tMoves = emitEdgeMoves t as
                      eMoves = emitEdgeMoves e bs
                      -- Branch over tMoves + jmp t if rp == 0
                      skipThen = length tMoves + 2
                   in a64Cat
                        [ a64Insns preP,
                          a64Insns [E.CbzX rp skipThen],
                          a64Insns tMoves,
                          A64Frag [E.BX 0] [(0, blkLbl t, AB)],
                          a64Insns eMoves,
                          if Just e == nextBid then a64Insns [] else A64Frag [E.BX 0] [(0, blkLbl e, AB)]
                        ]
        IR.TTailCall c args ->
          -- Fallback: execute as call + ret (safe for all arities)
          let retTy = IR.calleeResult c
              typedArgs = zip args (IR.calleeParams c)
              (gArgs, fArgs) = partitionParams typedArgs
              gRegMoves = [(Reg r, locOf a) | (r, (a, _)) <- zip [0 .. 7] gArgs]
              fRegMoves = [(Reg r, locOf a) | (r, (a, _)) <- zip [0 .. 7] fArgs]
              preCall =
                concatMap moveGprLoc (resolveParallelMoves (Reg 9) gRegMoves)
                  ++ concatMap moveFprLoc (resolveParallelMoves (Reg 16) fRegMoves)
              postRet =
                (if isExtern && regClassOf retTy == CFPR then [E.FmovXD 0 0] else [])
                  ++ epilogueInsns
           in a64Cat
                [ a64Insns preCall,
                  A64Frag [E.BL 0] [(0, IR.calleeName c, ABL)],
                  a64Insns postRet
                ]
        IR.TUnreachable _ -> a64Insns (a64PoisonIfClear solFuelTrap ++ [E.MovZ 0 0 0] ++ epilogueInsns)
        IR.TRetProduct _ -> error "SolJit A64: TRetProduct not allowed"

      orderedBlocks = entryBlock : [b | b <- blocks, IR.bId b /= IR.fnEntry fn]
      nextBids = map (Just . IR.bId) (drop 1 orderedBlocks) ++ [Nothing]
      emitBlock (b, nBid) =
        let body = a64Cat (map emitInstr (IR.bInstrs b) ++ [emitTerm nBid (IR.bTerm b)])
         in (body, Just (blkLbl (IR.bId b)))
   in (a64Insns prologueInsns, Just fnLbl) : map emitBlock (zip orderedBlocks nextBids)

partitionParams :: [(a, IR.Ty)] -> ([(a, IR.Ty)], [(a, IR.Ty)])
partitionParams = foldr step ([], [])
  where
    step p@(_, t) (gs, fs) = case regClassOf t of
      CGPR -> (p : gs, fs)
      CFPR -> (gs, p : fs)

-- ===========================================================================
-- x86-64 (System V AMD64) In-Memory Code Generator
-- ===========================================================================
-- Reuses `allocSolFn x64Pool` and `resolveParallelMoves`.

data X64Frag = X64Frag [Word8] [(Int, String)]

x64Bytes :: [Word8] -> X64Frag
x64Bytes bs = X64Frag bs []

x64Cat :: [X64Frag] -> X64Frag
x64Cat = foldl' cat (X64Frag [] [])
  where
    cat (X64Frag b1 f1) (X64Frag b2 f2) =
      let off = length b1
       in X64Frag (b1 ++ b2) (f1 ++ [(o + off, l) | (o, l) <- f2])

i32 :: Int32 -> [Word8]
i32 v = let u = fromIntegral v :: Word32 in [fromIntegral (u `shiftR` s .&. 0xFF) | s <- [0, 8, 16, 24]]

i64 :: Int64 -> [Word8]
i64 v = let u = fromIntegral v :: Word64 in [fromIntegral (u `shiftR` s .&. 0xFF) | s <- [0, 8, 16, 24, 32, 40, 48, 56]]

rex :: Bool -> Int -> Int -> Int -> Word8
rex w r x b = 0x40 .|. (if w then 8 else 0) .|. (if r >= 8 then 4 else 0) .|. (if x >= 8 then 2 else 0) .|. (if b >= 8 then 1 else 0)

modrm :: Int -> Int -> Int -> Word8
modrm md reg rm = fromIntegral (((md .&. 3) `shiftL` 6) .|. ((reg .&. 7) `shiftL` 3) .|. (rm .&. 7))

sib :: Int -> Int -> Int -> Word8
sib sc ix bs = fromIntegral (((sc .&. 3) `shiftL` 6) .|. ((ix .&. 7) `shiftL` 3) .|. (bs .&. 7))

xMovRR :: Int -> Int -> [Word8]
xMovRR d s = if d == s then [] else [rex True s 0 d, 0x89, modrm 3 s d]

xMovImm64 :: Int -> Int64 -> [Word8]
xMovImm64 d v = [rex True 0 0 d, 0xB8 + fromIntegral (d .&. 7)] ++ i64 v

-- [rbp - 8*(slot+1)]
xLoadSpill :: Int -> Int -> [Word8]
xLoadSpill d s = [rex True d 0 5, 0x8B, modrm 2 d 5] ++ i32 (fromIntegral (-(8 * (s + 1))))

xStoreSpill :: Int -> Int -> [Word8]
xStoreSpill s r = [rex True r 0 5, 0x89, modrm 2 r 5] ++ i32 (fromIntegral (-(8 * (s + 1))))

xMovsdRR :: Int -> Int -> [Word8]
xMovsdRR d s = if d == s then [] else [0xF2] ++ [rex False d 0 s | d >= 8 || s >= 8] ++ [0x0F, 0x10, modrm 3 d s]

xLoadFSpill :: Int -> Int -> [Word8]
xLoadFSpill d s = [0xF2] ++ [rex False d 0 5 | d >= 8] ++ [0x0F, 0x10, modrm 2 d 5] ++ i32 (fromIntegral (-(8 * (s + 1))))

xStoreFSpill :: Int -> Int -> [Word8]
xStoreFSpill s r = [0xF2] ++ [rex False r 0 5 | r >= 8] ++ [0x0F, 0x11, modrm 2 r 5] ++ i32 (fromIntegral (-(8 * (s + 1))))

xMovqDX :: Int -> Int -> [Word8] -- movq xmmD, rS
xMovqDX d s = [0x66, rex True d 0 s, 0x0F, 0x6E, modrm 3 d s]

xMovqXD :: Int -> Int -> [Word8] -- movq rD, xmmS
xMovqXD d s = [0x66, rex True s 0 d, 0x0F, 0x7E, modrm 3 s d]

xPush :: Int -> [Word8]
xPush r = [rex False 0 0 r | r >= 8] ++ [0x50 + fromIntegral (r .&. 7)]

xPop :: Int -> [Word8]
xPop r = [rex False 0 0 r | r >= 8] ++ [0x58 + fromIntegral (r .&. 7)]

-- Poison [rbx] with pval if [rbx] > solFuelOverflow. Clobbers r10, r11.
xPoisonIfClear :: Int64 -> [Word8]
xPoisonIfClear pval =
  let setP = xMovImm64 11 pval ++ [0x4C, 0x89, 0x1B] -- mov [rbx], r11
   in xMovImm64 10 solFuelOverflow
        ++ [0x4C, 0x39, 0x13] -- cmp [rbx], r10
        ++ [0x7E, fromIntegral (length setP)] -- jle skip
        ++ setP

assembleSolX64 :: IR.Name -> IR.Program -> Either String [Word8]
assembleSolX64 driverName prog = do
  drvFn <- maybe (Left ("SolJit X64: missing driver " ++ driverName)) Right (M.lookup driverName prog)
  let otherFns = [f | (n, f) <- M.toList prog, n /= driverName]
      orderedFns = (True, drvFn) : [(False, f) | f <- otherFns]
      laid = concatMap (uncurry emitFnX64) orderedFns
      offs = scanl (\acc (X64Frag bs _, _) -> acc + length bs) 0 laid
      labels = M.fromList [(l, o) | ((_, Just l), o) <- zip laid offs]
  concat <$> mapM (patchX64 labels) (zip offs (map fst laid))
  where
    patchX64 labels (base, X64Frag bs fx) = do
      let patches = M.fromList fx
          go i [] = Right []
          go i xs@(x : xs') = case M.lookup i patches of
            Just l -> case M.lookup l labels of
              Nothing -> Left ("SolJit X64: unknown label " ++ l)
              Just t ->
                let rel = fromIntegral (t - (base + i + 4)) :: Int32
                 in (i32 rel ++) <$> go (i + 4) (drop 4 xs)
            Nothing -> (x :) <$> go (i + 1) xs'
      go 0 bs

emitFnX64 :: Bool -> IR.Fn -> [(X64Frag, Maybe String)]
emitFnX64 isExtern fn =
  let ar = allocSolFn x64Pool isExtern fn
      blocks = IR.fnBlocks fn
      fnLbl = IR.fnName fn
      blkLbl (IR.BId i) = fnLbl ++ ".b" ++ show i
      entryBlock = findEntryBlock fn blocks
      entryParams = if isExtern then drop 1 (IR.bParams entryBlock) else IR.bParams entryBlock
      blockParamsMap = M.fromList [(IR.bId b, IR.bParams b) | b <- blocks]
      (inGprPs, inFprPs) = partitionParams entryParams

      savedGPRs = if isExtern then 3 : arSavedGPR ar else arSavedGPR ar -- 3 = rbx
      nSpills = arSpills ar
      -- After push rbp (16-aligned with return addr) + push savedGPRs:
      -- ensure sub rsp keeps 16-byte alignment before any call
      rawBytes = nSpills * 8
      savedCount = length savedGPRs
      alignPad = if even savedCount then ((rawBytes + 15) `div` 16) * 16 else ((rawBytes + 8 + 15) `div` 16) * 16 - 8
      frameBytes = max 0 alignPad

      locOf v = M.findWithDefault (error ("SolJit X64: unallocated " ++ show v)) v (arLoc ar)

      loadGpr sc v = case locOf v of
        Reg r -> (r, [])
        Spill s -> (sc, xLoadSpill sc s)

      dstGpr sc v = case locOf v of
        Reg d -> (d, [])
        Spill s -> (sc, xStoreSpill s sc)

      loadFpr sc v = case locOf v of
        Reg r -> (r, [])
        Spill s -> (sc, xLoadFSpill sc s)

      dstFpr sc v = case locOf v of
        Reg d -> (d, [])
        Spill s -> (sc, xStoreFSpill s sc)

      moveGprLoc (dst, src) = case (dst, src) of
        (Reg d, Reg s) -> xMovRR d s
        (Reg d, Spill s) -> xLoadSpill d s
        (Spill d, Reg s) -> xStoreSpill d s
        (Spill d, Spill s) -> if d == s then [] else xLoadSpill 11 s ++ xStoreSpill d 11

      moveFprLoc (dst, src) = case (dst, src) of
        (Reg d, Reg s) -> xMovsdRR d s
        (Reg d, Spill s) -> xLoadFSpill d s
        (Spill d, Reg s) -> xStoreFSpill d s
        (Spill d, Spill s) -> if d == s then [] else xLoadFSpill 15 s ++ xStoreFSpill d 15

      emitEdgeMoves target args =
        let params = M.findWithDefault [] target blockParamsMap
            gMoves = [(locOf p, locOf a) | ((p, t), a) <- zip params args, regClassOf t == CGPR]
            fMoves = [(locOf p, locOf a) | ((p, t), a) <- zip params args, regClassOf t == CFPR]
         in concatMap moveGprLoc (resolveParallelMoves (Reg 10) gMoves)
              ++ concatMap moveFprLoc (resolveParallelMoves (Reg 14) fMoves)

      -- Extern SysV args: rdi(7)=fuel, rsi(6), rdx(2), rcx(1), r8(8)
      extArgRegs = [6, 2, 1, 8]
      prologueBytes =
        [0x55, 0x48, 0x89, 0xE5] -- push rbp; mov rbp, rsp
          ++ concatMap xPush savedGPRs
          ++ (if frameBytes > 0 then [0x48, 0x81, 0xEC] ++ i32 (fromIntegral frameBytes) else [])
          ++ ( if isExtern
                 then
                   let fMoves = [(locOf v, r) | (r, (v, t)) <- zip extArgRegs entryParams, regClassOf t == CFPR]
                       gMoves = [(locOf v, Reg r) | (r, (v, t)) <- zip extArgRegs entryParams, regClassOf t == CGPR]
                       emitF (Reg d, r) = xMovqDX d r
                       emitF (Spill s, r) = xStoreSpill s r
                    in xMovRR 3 7 -- mov rbx, rdi
                         ++ concatMap emitF fMoves
                         ++ concatMap moveGprLoc (resolveParallelMoves (Reg 10) gMoves)
                 else
                   let gRegMoves = [(locOf v, Reg r) | (r, (v, _)) <- zip (rpArgGPR x64Pool) inGprPs]
                       fRegMoves = [(locOf v, Reg r) | (r, (v, _)) <- zip (rpArgFPR x64Pool) inFprPs]
                       -- Stack args sit at [rbp + 16 + 8*k]
                       gStack =
                         concat
                           [ let loadAt d = [rex True d 0 5, 0x8B, modrm 2 d 5] ++ i32 (fromIntegral (16 + 8 * k))
                              in case locOf v of
                                   Reg d -> loadAt d
                                   Spill s -> loadAt 10 ++ xStoreSpill s 10
                           | (k, (v, _)) <- zip [0 ..] (drop 6 inGprPs)
                           ]
                       nGS = max 0 (length inGprPs - 6)
                       fStack =
                         concat
                           [ let loadAt d = [0xF2] ++ [rex False d 0 5 | d >= 8] ++ [0x0F, 0x10, modrm 2 d 5] ++ i32 (fromIntegral (16 + 8 * (nGS + k)))
                              in case locOf v of
                                   Reg d -> loadAt d
                                   Spill s -> loadAt 14 ++ xStoreFSpill s 14
                           | (k, (v, _)) <- zip [0 ..] (drop 8 inFprPs)
                           ]
                    in concatMap moveGprLoc (resolveParallelMoves (Reg 10) gRegMoves)
                         ++ concatMap moveFprLoc (resolveParallelMoves (Reg 14) fRegMoves)
                         ++ gStack
                         ++ fStack
             )

      epilogueBytes =
        (if frameBytes > 0 then [0x48, 0x81, 0xC4] ++ i32 (fromIntegral frameBytes) else [])
          ++ concatMap xPop (reverse savedGPRs)
          ++ [0x5D, 0xC3] -- pop rbp; ret

      icc = \case IR.Lt -> 0x9C; IR.Le -> 0x9E; IR.Gt -> 0x9F; IR.Ge -> 0x9D; IR.Eq -> 0x94; IR.Ne -> 0x95
      ovf = xPoisonIfClear solFuelOverflow

      -- Indexed load/store via r10 = base + 8*idx (rBase is never r11)
      leaBaseIdx rBase rIdx =
        xMovRR 11 rIdx
          ++ [0x49, 0xC1, 0xE3, 0x03] -- shl r11, 3
          ++ [rex True rBase 0 11, 0x01, modrm 3 rBase 11] -- add r11, rBase
          ++ xMovRR 10 11

      emitInstr (IR.Instr mDef op) = case (mDef, op) of
        (Just (v, _), IR.OConstRaw64 n) ->
          let (d, post) = dstGpr 10 v
           in x64Bytes (xMovImm64 d n ++ post)
        (Just (v, _), IR.OConstF64 w) ->
          let (d, post) = dstFpr 14 v
           in x64Bytes (xMovImm64 10 (fromIntegral w) ++ xMovqDX d 10 ++ post)
        (Just (v, _), IR.OSolArith aop a b) ->
          let (ra, preA) = loadGpr 10 a
              (rb, preB) = loadGpr 11 b
              (d, post) = dstGpr 10 v
              body = case aop of
                IR.Add ->
                  xMovRR 10 ra
                    ++ [rex True rb 0 10, 0x01, modrm 3 rb 10] -- add r10, rb
                    ++ [0x71, fromIntegral (length ovf)] -- jno ok
                    ++ ovf
                    ++ xMovRR d 10
                IR.Sub ->
                  xMovRR 10 ra
                    ++ [rex True rb 0 10, 0x29, modrm 3 rb 10] -- sub r10, rb
                    ++ [0x71, fromIntegral (length ovf)] -- jno ok
                    ++ ovf
                    ++ xMovRR d 10
                IR.Mul ->
                  xMovRR 10 ra
                    ++ [rex True 10 0 rb, 0x0F, 0xAF, modrm 3 10 rb] -- imul r10, rb
                    ++ [0x71, fromIntegral (length ovf)] -- jno ok
                    ++ ovf
                    ++ xMovRR d 10
                IR.Div ->
                  -- Preserve rax(0), rdx(2) on stack around idiv
                  let pZero = xPoisonIfClear solFuelPoison
                      divBody =
                        [ 0x48, 0x99, -- cqo
                          0x49, 0xF7, 0xFB, -- idiv r11
                          0x48, 0x85, 0xD2, -- test rdx, rdx
                          0x74, 0x0A, -- jz done
                          0x4C, 0x31, 0xDA, -- xor rdx, r11
                          0x79, 0x05, -- jns done
                          0x48, 0x83, 0xE8, 0x01 -- sub rax, 1
                        ]
                      neg1 =
                        [ 0x49, 0x83, 0xFB, 0xFF, -- cmp r11, -1
                          0x75, fromIntegral (8 + length ovf), -- jne divBody
                          0x48, 0xF7, 0xD8, -- neg rax
                          0x71, fromIntegral (length ovf + length divBody + 2) -- jno done
                        ]
                          ++ ovf
                          ++ [0xEB, fromIntegral (length divBody)]
                      zeroChk =
                        [ 0x4D, 0x85, 0xDB, -- test r11, r11
                          0x75, fromIntegral (length pZero + 5) -- jnz neg1
                        ]
                          ++ pZero
                          ++ [0x31, 0xC0, 0xEB, fromIntegral (length neg1 + length divBody)] -- xor eax,eax; jmp done
                   in xMovRR 10 ra
                        ++ xMovRR 11 rb
                        ++ xPush 0
                        ++ xPush 2
                        ++ xMovRR 0 10
                        ++ zeroChk
                        ++ neg1
                        ++ divBody
                        ++ xMovRR 10 0
                        ++ xPop 2
                        ++ xPop 0
                        ++ xMovRR d 10
           in x64Bytes (preA ++ preB ++ body ++ post)
        (Just (v, _), IR.OSolArithU aop a b) ->
          let (ra, preA) = loadGpr 10 a
              (rb, preB) = loadGpr 11 b
              (d, post) = dstGpr 10 v
              body = case aop of
                IR.Add -> xMovRR 10 ra ++ [rex True rb 0 10, 0x01, modrm 3 rb 10] ++ xMovRR d 10
                IR.Sub -> xMovRR 10 ra ++ [rex True rb 0 10, 0x29, modrm 3 rb 10] ++ xMovRR d 10
                IR.Mul -> xMovRR 10 ra ++ [rex True 10 0 rb, 0x0F, 0xAF, modrm 3 10 rb] ++ xMovRR d 10
                IR.Div ->
                  xMovRR 10 ra
                    ++ xMovRR 11 rb
                    ++ xPush 0
                    ++ xPush 2
                    ++ xMovRR 0 10
                    ++ [0x48, 0x99, 0x49, 0xF7, 0xFB, 0x48, 0x85, 0xD2, 0x74, 0x0A, 0x4C, 0x31, 0xDA, 0x79, 0x05, 0x48, 0x83, 0xE8, 0x01]
                    ++ xMovRR 10 0
                    ++ xPop 2
                    ++ xPop 0
                    ++ xMovRR d 10
           in x64Bytes (preA ++ preB ++ body ++ post)
        (Just (v, _), IR.ORawCmp cc a b) ->
          let (ra, preA) = loadGpr 10 a
              (rb, preB) = loadGpr 11 b
              (d, post) = dstGpr 10 v
           in x64Bytes
                ( preA
                    ++ preB
                    ++ [rex True rb 0 ra, 0x39, modrm 3 rb ra] -- cmp ra, rb
                    ++ [0x41, 0x0F, icc cc, 0xC2, 0x4D, 0x0F, 0xB6, 0xD2] -- setcc r10b; movzx r10, r10b
                    ++ xMovRR d 10
                    ++ post
                )
        (Just (v, _), IR.OF64Bin fop a b) ->
          let (da, preA) = loadFpr 14 a
              (db, preB) = loadFpr 15 b
              (dd, post) = dstFpr 14 v
              opc = case fop of IR.FAdd -> 0x58; IR.FSub -> 0x5C; IR.FMul -> 0x59; IR.FDiv -> 0x5E; IR.FSqrt -> 0x51
           in x64Bytes
                ( preA
                    ++ preB
                    ++ xMovsdRR 14 da
                    ++ [0xF2, rex False 14 0 db, 0x0F, opc, modrm 3 14 db]
                    ++ xMovsdRR dd 14
                    ++ post
                )
        (Just (v, _), IR.OF64Unary uop a) ->
          let (da, preA) = loadFpr 14 a
              (dd, post) = dstFpr 14 v
              opBytes = case uop of
                IR.FUSqrt -> [0xF2, rex False 14 0 da, 0x0F, 0x51, modrm 3 14 da]
                IR.FUFloor -> [0x66, rex False 14 0 da, 0x0F, 0x3A, 0x0B, modrm 3 14 da, 0x09] -- roundsd xmm14, da, 9
                IR.FURint -> [0x66, rex False 14 0 da, 0x0F, 0x3A, 0x0B, modrm 3 14 da, 0x08] -- roundsd xmm14, da, 8
           in x64Bytes (preA ++ opBytes ++ xMovsdRR dd 14 ++ post)
        (Just (v, _), IR.OF64Cmp cc a b) ->
          let (da, preA) = loadFpr 14 a
              (db, preB) = loadFpr 15 b
              (d, post) = dstGpr 10 v
              ucom x y = [0x66] ++ [rex False x 0 y | x >= 8 || y >= 8] ++ [0x0F, 0x2E, modrm 3 x y]
              -- Same NaN-safe patterns as Sol.AsmX64
              cmpSeq = case cc of
                IR.Gt -> ucom da db ++ [0x41, 0x0F, 0x97, 0xC2] -- seta r10b
                IR.Ge -> ucom da db ++ [0x41, 0x0F, 0x93, 0xC2] -- setae r10b
                IR.Lt -> ucom db da ++ [0x41, 0x0F, 0x97, 0xC2] -- seta r10b
                IR.Le -> ucom db da ++ [0x41, 0x0F, 0x93, 0xC2] -- setae r10b
                IR.Eq -> ucom da db ++ [0x41, 0x0F, 0x94, 0xC2, 0x41, 0x0F, 0x9B, 0xC3, 0x45, 0x20, 0xDA] -- sete r10b; setnp r11b; and r10b, r11b
                IR.Ne -> ucom da db ++ [0x41, 0x0F, 0x95, 0xC2, 0x41, 0x0F, 0x9A, 0xC3, 0x45, 0x08, 0xDA] -- setne r10b; setp r11b; or r10b, r11b
           in x64Bytes (preA ++ preB ++ cmpSeq ++ [0x4D, 0x0F, 0xB6, 0xD2] ++ xMovRR d 10 ++ post)
        (Just (v, _), IR.OF64FromRaw64 a) ->
          let (ra, preA) = loadGpr 10 a
              (dd, post) = dstFpr 14 v
           in x64Bytes (preA ++ [0xF2, rex True 14 0 ra, 0x0F, 0x2A, modrm 3 14 ra] ++ xMovsdRR dd 14 ++ post)
        (Just (v, _), IR.ORaw64FromF64 a) ->
          let (da, preA) = loadFpr 14 a
              (d, post) = dstGpr 10 v
           in x64Bytes (preA ++ [0xF2, rex True 10 0 da, 0x0F, 0x2C, modrm 3 10 da] ++ xMovRR d 10 ++ post)
        (Just (v, _), IR.ORaw64OfPred a) ->
          x64Bytes (moveGprLoc (locOf v, locOf a))
        (Just (v, _), IR.OPredOfRaw64 a) ->
          let (ra, preA) = loadGpr 10 a
              (d, post) = dstGpr 10 v
           in x64Bytes (preA ++ [rex True ra 0 ra, 0x85, modrm 3 ra ra, 0x41, 0x0F, 0x95, 0xC2, 0x4D, 0x0F, 0xB6, 0xD2] ++ xMovRR d 10 ++ post)
        (Just (v, _), IR.ONot a) ->
          let (ra, preA) = loadGpr 10 a
              (d, post) = dstGpr 10 v
           in x64Bytes (preA ++ [rex True ra 0 ra, 0x85, modrm 3 ra ra, 0x41, 0x0F, 0x94, 0xC2, 0x4D, 0x0F, 0xB6, 0xD2] ++ xMovRR d 10 ++ post)
        (Just (v, _), IR.OLoadIdx t base idx) ->
          let (rBase, preB) = loadGpr 10 base
              (rIdx, preI) = loadGpr 11 idx
              addr = leaBaseIdx rBase rIdx -- r10 = base + 8*idx
           in case t of
                IR.TF64 ->
                  let (dd, post) = dstFpr 14 v
                   in x64Bytes (preB ++ preI ++ addr ++ [0xF2, rex False dd 0 10, 0x0F, 0x10, modrm 0 dd 10] ++ post)
                _ ->
                  let (d, post) = dstGpr 10 v
                   in x64Bytes (preB ++ preI ++ addr ++ [rex True d 0 10, 0x8B, modrm 0 d 10] ++ post)
        (Nothing, IR.OStoreIdx t base idx val) ->
          let (rBase, preB) = loadGpr 10 base
              (rIdx, preI) = loadGpr 11 idx
              addr = leaBaseIdx rBase rIdx
           in case t of
                IR.TF64 ->
                  let (dVal, preV) = loadFpr 14 val
                   in x64Bytes (preB ++ preI ++ preV ++ addr ++ [0xF2, rex False dVal 0 10, 0x0F, 0x11, modrm 0 dVal 10])
                _ ->
                  let (rVal, preV) = loadGpr 11 val
                   in x64Bytes (preB ++ preI ++ addr ++ preV ++ [rex True rVal 0 10, 0x89, modrm 0 rVal 10])
        (Nothing, IR.OSolFuelTick) ->
          x64Bytes [0x48, 0xFF, 0x0B] -- dec qword [rbx]
        (Nothing, IR.OSolTrap) ->
          x64Bytes (xPoisonIfClear solFuelTrap)
        (Just (v, retTy), IR.OCall callee args) ->
          let typedArgs = zip args (IR.calleeParams callee)
              (gArgs, fArgs) = partitionParams typedArgs
              gRegMoves = [(Reg r, locOf a) | (r, (a, _)) <- zip (rpArgGPR x64Pool) gArgs]
              fRegMoves = [(Reg r, locOf a) | (r, (a, _)) <- zip (rpArgFPR x64Pool) fArgs]
              gStack = drop 6 gArgs
              fStack = drop 8 fArgs
              nStack = length gStack + length fStack
              stackBytes = ((nStack * 8 + 15) `div` 16) * 16
              pushStack =
                if stackBytes == 0
                  then []
                  else
                    [0x48, 0x81, 0xEC] ++ i32 (fromIntegral stackBytes)
                      ++ concat
                        [ let (r, pre) = loadGpr 10 a
                           in pre ++ [rex True r 0 4, 0x89, modrm 2 r 4, sib 0 4 4] ++ i32 (fromIntegral (8 * k))
                        | (k, (a, _)) <- zip [0 ..] gStack
                        ]
                      ++ concat
                        [ let (r, pre) = loadFpr 14 a
                           in pre ++ [0xF2] ++ [rex False r 0 4 | r >= 8] ++ [0x0F, 0x11, modrm 2 r 4, sib 0 4 4] ++ i32 (fromIntegral (8 * (length gStack + k)))
                        | (k, (a, _)) <- zip [0 ..] fStack
                        ]
              popStack = if stackBytes > 0 then [0x48, 0x81, 0xC4] ++ i32 (fromIntegral stackBytes) else []
              preCall =
                pushStack
                  ++ concatMap moveGprLoc (resolveParallelMoves (Reg 10) gRegMoves)
                  ++ concatMap moveFprLoc (resolveParallelMoves (Reg 14) fRegMoves)
              postCall =
                popStack
                  ++ case regClassOf retTy of
                    CFPR -> moveFprLoc (locOf v, Reg 0)
                    CGPR -> moveGprLoc (locOf v, Reg 0)
           in x64Cat
                [ x64Bytes preCall,
                  X64Frag [0xE8, 0, 0, 0, 0] [(1, IR.calleeName callee)],
                  x64Bytes postCall
                ]
        _ -> error ("SolJit X64: unsupported instruction " ++ show op)

      emitTerm nextBid = \case
        IR.TRet v ->
          let retMove = case (isExtern, regClassOf (IR.fnResult fn)) of
                (True, CFPR) -> case locOf v of
                  Reg d -> xMovqXD 0 d
                  Spill s -> xLoadSpill 0 s
                (False, CFPR) -> moveFprLoc (Reg 0, locOf v)
                (_, CGPR) -> moveGprLoc (Reg 0, locOf v)
           in x64Bytes (retMove ++ epilogueBytes)
        IR.TBr t as ->
          let moves = emitEdgeMoves t as
              jmp = if Just t == nextBid then x64Bytes [] else X64Frag [0xE9, 0, 0, 0, 0] [(1, blkLbl t)]
           in x64Cat [x64Bytes moves, jmp]
        IR.TCondBr p t as e bs ->
          let (rp, preP) = loadGpr 10 p
              tst = [rex True rp 0 rp, 0x85, modrm 3 rp rp] -- test rp, rp
           in if null as && null bs
                then
                  if Just e == nextBid
                    then x64Cat [x64Bytes (preP ++ tst), X64Frag [0x0F, 0x85, 0, 0, 0, 0] [(2, blkLbl t)]]
                    else
                      if Just t == nextBid
                        then x64Cat [x64Bytes (preP ++ tst), X64Frag [0x0F, 0x84, 0, 0, 0, 0] [(2, blkLbl e)]]
                        else
                          x64Cat
                            [ x64Bytes (preP ++ tst),
                              X64Frag [0x0F, 0x85, 0, 0, 0, 0] [(2, blkLbl t)],
                              X64Frag [0xE9, 0, 0, 0, 0] [(1, blkLbl e)]
                            ]
                else
                  let tMoves = emitEdgeMoves t as
                      eMoves = emitEdgeMoves e bs
                      tFrag = x64Cat [x64Bytes tMoves, X64Frag [0xE9, 0, 0, 0, 0] [(1, blkLbl t)]]
                      X64Frag tBytes _ = tFrag
                   in x64Cat
                        [ x64Bytes (preP ++ tst ++ [0x0F, 0x84] ++ i32 (fromIntegral (length tBytes))),
                          tFrag,
                          x64Bytes eMoves,
                          if Just e == nextBid then x64Bytes [] else X64Frag [0xE9, 0, 0, 0, 0] [(1, blkLbl e)]
                        ]
        IR.TTailCall c args ->
          let retTy = IR.calleeResult c
              typedArgs = zip args (IR.calleeParams c)
              (gArgs, fArgs) = partitionParams typedArgs
              gRegMoves = [(Reg r, locOf a) | (r, (a, _)) <- zip (rpArgGPR x64Pool) gArgs]
              fRegMoves = [(Reg r, locOf a) | (r, (a, _)) <- zip (rpArgFPR x64Pool) fArgs]
              preCall =
                concatMap moveGprLoc (resolveParallelMoves (Reg 10) gRegMoves)
                  ++ concatMap moveFprLoc (resolveParallelMoves (Reg 14) fRegMoves)
              postRet = (if isExtern && regClassOf retTy == CFPR then xMovqXD 0 0 else []) ++ epilogueBytes
           in x64Cat
                [ x64Bytes preCall,
                  X64Frag [0xE8, 0, 0, 0, 0] [(1, IR.calleeName c)],
                  x64Bytes postRet
                ]
        IR.TUnreachable _ -> x64Bytes (xPoisonIfClear solFuelTrap ++ [0x31, 0xC0] ++ epilogueBytes)
        IR.TRetProduct _ -> error "SolJit X64: TRetProduct not allowed"

      orderedBlocks = entryBlock : [b | b <- blocks, IR.bId b /= IR.fnEntry fn]
      nextBids = map (Just . IR.bId) (drop 1 orderedBlocks) ++ [Nothing]
      emitBlock (b, nBid) =
        let body = x64Cat (map emitInstr (IR.bInstrs b) ++ [emitTerm nBid (IR.bTerm b)])
         in (body, Just (blkLbl (IR.bId b)))
   in (x64Bytes prologueBytes, Just fnLbl) : map emitBlock (zip orderedBlocks nextBids)
