{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE TupleSections #-}

-- Sol/JitSSA.hs -- Lowering Sol pure numeric kernels (Sol.JitCore) into the
-- shared typed SSA IR (Codegen.IR) under the SolJitIR profile.
--
-- This is the shared middle-end for Sol
-- recursion-scheme kernels (`map`, `filter`, `foldl`, `vecmap`, `vecfilter`,
-- `vecfold`, `vecmapr`). Every lowered program is verified with
-- `Codegen.Verify.verifyProgramProfile SolJitIR`.
module Sol.JitSSA
  ( jtyToTy,
    checkedTypeToJTy,
    projectBinderSigs,
    crossCheckBinderSigs,
    SSALowerEnv (..),
    SSAVecAcc (..),
    lowerVariantSSA,
    lowerDualSSA,
    driverListSSA,
    driverVecSSA,
    driverVecMapRSSA,
    buildListProgram,
    buildVecProgram,
    buildVecMapRProgram,
    mangleVSSA,
  ) where

import qualified Codegen.IR as IR
import Codegen.Verify (verifyProgramProfile)
import Control.Monad (forM)
import Control.Monad.State.Strict
import Data.Bits (shiftL, (.&.), (.|.))
import Data.List (nub)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import GHC.Float (castDoubleToWord64, castWord32ToFloat, float2Double)
import qualified Sol.Bytecode as B
import Sol.JitCore
import Sol.Lang (Core (..), Name, Prog)
import Type.Syntax (Type (..))

-- Map Sol JIT numeric types to SolJitIR representations.
-- JI (exact signed 64-bit integer) -> TRaw W64
-- JT (a Bool, 0 or 1) -> TRaw W64
-- JD / JW (IEEE binary64) -> TF64
-- JB (bottom, e.g. from `error` trap) -> TRaw W64
jtyToTy :: JTy -> IR.Ty
jtyToTy t = if isF t then IR.TF64 else IR.TRaw IR.W64

-- Map a checked Core.Typed scalar type to Sol.JitCore's JTy for J1 cross-checking.
checkedTypeToJTy :: Type -> Maybe JTy
checkedTypeToJTy = \case
  TC "Int" -> Just JI
  TC "Bool" -> Just JT
  TC "F64" -> Just JD
  TC "F32" -> Just JD
  _ -> Nothing

projectBinderSigs :: M.Map Name ([Type], Type) -> BinderSigs
projectBinderSigs = M.map (\(args, ret) -> (map checkedTypeToJTy args, checkedTypeToJTy ret))

-- Cross-check checked Core.Typed binder signatures against Sol.JitCore's
-- inferred variant signatures. Returns a list of mismatches (empty = agreement).
crossCheckBinderSigs :: BinderSigs -> M.Map VKey JTy -> [String]
crossCheckBinderSigs checkedSigs inferredSigs =
  concatMap checkOne (M.toList inferredSigs)
  where
    checkOne ((name, argTys), retTy) = case M.lookup name checkedSigs of
      Nothing -> []
      Just (cArgs, _) | length cArgs /= length argTys -> [name ++ ": checked arity mismatch"]
      Just (cArgs, cRet) ->
        let argErrs =
              [ name ++ " param " ++ show i ++ ": checked=" ++ show ct ++ " vs inferred=" ++ show it
              | (i, (cTy, it)) <- zip [(0 :: Int) ..] (zip cArgs argTys),
                Just ct <- [cTy],
                it /= JB && it /= ct
              ]
            retErrs = case cRet of
              Just ct | retTy /= JB && retTy /= ct ->
                [name ++ " result: checked=" ++ show ct ++ " vs inferred=" ++ show retTy]
              _ -> []
         in argErrs ++ retErrs

validateSigs :: BinderSigs -> M.Map VKey JTy -> Either String ()
validateSigs checked inferred = case crossCheckBinderSigs checked inferred of
  [] -> Right ()
  errs -> Left ("JitSSA: checked binder mismatch: " ++ unwords errs)

-- A record occupies one argument even when stored in multiple columns.
elementTy :: Bool -> [JTy] -> JTy
elementTy True [t] = t
elementTy _ _ = JB

mangleVSSA :: String -> VKey -> IR.Name
mangleVSSA pre (n, ats) =
  pre ++ map (\c -> if c `elem` ['a' .. 'z'] ++ ['A' .. 'Z'] ++ ['0' .. '9'] then c else '_') n ++ "_" ++ map tyChar ats

-- ---------------------------------------------------------------------
-- SSA Builder monad
-- ---------------------------------------------------------------------

data BState = BState
  { bsNextV :: !Int,
    bsNextB :: !Int,
    bsCurB :: !IR.BId,
    bsCurParams :: ![(IR.VId, IR.Ty)],
    bsCurInstrs :: ![IR.Instr], -- reversed
    bsBlocks :: ![IR.Block] -- reversed
  }

type Builder = State BState

freshV :: Builder IR.VId
freshV = state $ \s -> (IR.VId (bsNextV s), s {bsNextV = bsNextV s + 1})

freshB :: Builder IR.BId
freshB = state $ \s -> (IR.BId (bsNextB s), s {bsNextB = bsNextB s + 1})

emitVoid :: IR.Op -> Builder ()
emitVoid op = modify' $ \s -> s {bsCurInstrs = IR.Instr Nothing op : bsCurInstrs s}

emitVal :: IR.Ty -> IR.Op -> Builder IR.VId
emitVal ty op = do
  v <- freshV
  modify' $ \s -> s {bsCurInstrs = IR.Instr (Just (v, ty)) op : bsCurInstrs s}
  pure v

finishBlock :: IR.Term -> Builder ()
finishBlock term = modify' $ \s ->
  let blk = IR.Block (bsCurB s) (bsCurParams s) (reverse (bsCurInstrs s)) term
   in s {bsBlocks = blk : bsBlocks s, bsCurInstrs = [], bsCurParams = []}

startBlock :: IR.BId -> [(IR.VId, IR.Ty)] -> Builder ()
startBlock bid ps = modify' $ \s -> s {bsCurB = bid, bsCurParams = ps, bsCurInstrs = []}

buildFn :: IR.Name -> [IR.Name] -> [(IR.Name, IR.Ty)] -> IR.Ty -> ([IR.VId] -> Builder ()) -> IR.Fn
buildFn name srcParams params resTy body =
  let entryBid = IR.BId 0
      paramVIds = [IR.VId i | i <- [0 .. length params - 1]]
      entryParams = zip paramVIds (map snd params)
      initSt = BState (length params) 1 entryBid entryParams [] []
      endSt = execState (body paramVIds) initSt
   in IR.Fn name srcParams resTy entryBid (reverse (bsBlocks endSt))

-- ---------------------------------------------------------------------
-- Core -> SolJitIR SSA lowering
-- ---------------------------------------------------------------------

data SSAVecAcc = SSAVecAcc
  { svaParam :: Name,
    svaScalar :: Bool,
    svaColTys :: [JTy],
    svaColsV :: IR.VId, -- TAddr (cols**)
    svaIdxV :: IR.VId -- TRaw W64 (row index)
  }

data SSALowerEnv = SSALowerEnv
  { sleSigs :: M.Map VKey JTy,
    sleCl :: M.Map Name ([Name], Core),
    slePre :: String,
    sleVec :: Maybe SSAVecAcc
  }

coerceSSA :: (IR.VId, JTy) -> JTy -> Builder IR.VId
coerceSSA (v, from) to
  | from == JB =
      if isF to
        then emitVal IR.TF64 (IR.OConstF64 0)
        else pure v
  | (from == JT) /= (to == JT) = error ("JitSSA coerce: a Bool and a number, " ++ show from ++ " -> " ++ show to ++ " (inference bug)")
  | isF from == isF to = pure v
  | not (isF from) = emitVal IR.TF64 (IR.OF64FromRaw64 v)
  | otherwise = error ("JitSSA coerce: demotion " ++ show from ++ " -> " ++ show to ++ " (inference bug)")

tyOfSSA :: SSALowerEnv -> S.Set Name -> M.Map Name (IR.VId, JTy) -> Core -> JTy
tyOfSSA le es env e =
  let tenv = M.map snd env
      r = case sleVec le of
        Just va -> tyExprV (sleSigs le) (sleCl le) (svaScalar va) (svaColTys va) es tenv e
        Nothing -> tyExpr (sleSigs le) (sleCl le) tenv e
   in maybe (error ("JitSSA tyOf: untypeable subterm survived the guard: " ++ show e)) fst r

lowerExprSSA :: SSALowerEnv -> S.Set Name -> M.Map Name (IR.VId, JTy) -> Core -> Builder (IR.VId, JTy)
lowerExprSSA le es0 env0 e0 = go es0 env0 e0
  where
    go es env = \case
      CInt i -> do
        v <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 (fromIntegral i))
        pure (v, JI)
      CApp (CVar "error") (CStr _) -> do
        emitVoid IR.OSolTrap
        v <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 0)
        pure (v, JB)
      CApp (CApp (CVar "f64frombits") (CInt hi)) (CInt lo) -> do
        let w = fromIntegral ((fromIntegral hi `shiftL` 32) .|. (fromIntegral lo .&. 0xFFFFFFFF) :: Integer)
        v <- emitVal IR.TF64 (IR.OConstF64 w)
        pure (v, JD)
      CApp (CVar "f32frombits") (CInt b) -> do
        let w = castDoubleToWord64 (float2Double (castWord32ToFloat (fromIntegral b)))
        v <- emitVal IR.TF64 (IR.OConstF64 w)
        pure (v, JD)
      CVar x
        | Just va <- sleVec le, S.member x es -> loadCol va 0
        | Just vt <- M.lookup x env -> pure vt
        | Just ret <- M.lookup (x, []) (sleSigs le) -> do
            let c = IR.Callee (mangleVSSA (slePre le) (x, [])) IR.Local [] (jtyToTy ret)
            v <- emitVal (jtyToTy ret) (IR.OCall c [])
            pure (v, ret)
        | otherwise -> error ("JitSSA lower: unbound " ++ x)
      CProj k (CVar x)
        | Just va <- sleVec le, S.member x es -> loadCol va k
      CLet x (CVar v) b | S.member v es -> go (S.insert x es) env b
      CLet x a b -> do
        va <- go es env a
        go (S.delete x es) (M.insert x va env) b
      CIf c t f -> do
        (vc, _) <- go es env c
        vp <- emitVal IR.TPred (IR.OPredOfRaw64 vc)
        let tj = fromMaybe (error "JitSSA lower: a Bool joins a number (inference bug)") (joinT (tyOfSSA le es env t) (tyOfSSA le es env f))
            resTy = jtyToTy tj
        bThen <- freshB
        bElse <- freshB
        bJoin <- freshB
        vJoin <- freshV
        finishBlock (IR.TCondBr vp bThen [] bElse [])
        startBlock bThen []
        vt <- go es env t
        vt' <- coerceSSA vt tj
        finishBlock (IR.TBr bJoin [vt'])
        startBlock bElse []
        vf <- go es env f
        vf' <- coerceSSA vf tj
        finishBlock (IR.TBr bJoin [vf'])
        startBlock bJoin [(vJoin, resTy)]
        pure (vJoin, tj)
      CTagEq 1 v e -> do
        (ve, _) <- go es env e
        vz <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 0)
        vp <- emitVal IR.TPred (IR.ORawCmp (if v == 1 then IR.Ne else IR.Eq) ve vz)
        vr <- emitVal (IR.TRaw IR.W64) (IR.ORaw64OfPred vp)
        pure (vr, JT)
      CMk 1 b [] -> do
        v <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 (fromIntegral b))
        pure (v, JT)
      e@CApp {} ->
        let (h, args) = B.spine e
         in case h of
              CVar g
                | Just op <- M.lookup g B.arithOps,
                  [x, y] <- args,
                  not (M.member g env),
                  not (S.member g es) -> do
                    let ty0 = tyOfSSA le es env y
                    (vx, tx) <- go es env x
                    let rt = promoT tx ty0
                    vx' <- if isF rt then coerceSSA (vx, tx) JD else pure vx
                    (vy, ty) <- go es env y
                    vy' <- if isF rt then coerceSSA (vy, ty) JD else pure vy
                    lowerArith op rt vx' vy'
                | Just (ps, _) <- M.lookup g numPrims,
                  not (M.member g env),
                  not (S.member g es) -> do
                    vs <- forM (zip ps args) $ \(p, a) -> do
                      va <- go es env a
                      coerceSSA va p
                    lowerNumPrim g vs
                | not (M.member g env),
                  not (S.member g es) -> do
                    vts <- mapM (go es env) args
                    let tys = map snd vts
                        key = (g, tys)
                    case M.lookup key (sleSigs le) of
                      Just ret -> do
                        let c = IR.Callee (mangleVSSA (slePre le) key) IR.Local (map jtyToTy tys) (jtyToTy ret)
                        v <- emitVal (jtyToTy ret) (IR.OCall c (map fst vts))
                        pure (v, ret)
                      Nothing -> error ("JitSSA lower: missing variant " ++ g ++ "/" ++ map tyChar tys)
              _ -> error "JitSSA lower: non-compilable application survived the guard"
      other -> error ("JitSSA lower: non-compilable node survived the guard: " ++ show other)

    loadCol va k = do
      let t = svaColTys va !! k
      vk <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 (fromIntegral k))
      vBase <- emitVal IR.TAddr (IR.OLoadIdx IR.TAddr (svaColsV va) vk)
      vElem <- emitVal (jtyToTy t) (IR.OLoadIdx (jtyToTy t) vBase (svaIdxV va))
      pure (vElem, t)

    lowerArith op rt vx vy = case op of
      B.OAdd -> bin IR.Add IR.FAdd
      B.OSub -> bin IR.Sub IR.FSub
      B.OMul -> bin IR.Mul IR.FMul
      B.ODiv -> case rt of
        JW -> error "JitSSA arith: ODiv on JW operands (inference bug)"
        _ -> bin IR.Div IR.FDiv
      B.OLt -> cmp IR.Lt
      B.OLe -> cmp IR.Le
      B.OGt -> cmp IR.Gt
      B.OGe -> cmp IR.Ge
      B.OEq -> cmp IR.Eq
      B.ONe -> cmp IR.Ne
      where
        bin iop fop
          | isF rt = (,rt) <$> emitVal IR.TF64 (IR.OF64Bin fop vx vy)
          | otherwise = (,rt) <$> emitVal (IR.TRaw IR.W64) (IR.OSolArith iop vx vy)
        cmp cc = do
          vp <-
            if isF rt
              then emitVal IR.TPred (IR.OF64Cmp cc vx vy)
              else emitVal IR.TPred (IR.ORawCmp cc vx vy)
          vr <- emitVal (IR.TRaw IR.W64) (IR.ORaw64OfPred vp)
          pure (vr, JT)

    lowerNumPrim g vs = case (g, vs) of
      ("Num.div", [a, b]) -> (,JD) <$> emitVal IR.TF64 (IR.OF64Bin IR.FDiv a b)
      ("Num.floorDiv", [a, b]) -> (,JI) <$> emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Div a b)
      ("Num.trunc", [a]) -> pure (a, JI)
      ("F64.ofInt", [a]) -> pure (a, JD) -- its JD argument is already promoted
      ("F32.ofF64", [a]) -> (,JD) <$> emitVal IR.TF64 (IR.OF64Unary IR.FURound32 a)
      ("Num.sqrt", [a]) -> (,JD) <$> emitVal IR.TF64 (IR.OF64Unary IR.FUSqrt a)
      ("Num.floor", [a]) -> emitVal IR.TF64 (IR.OF64Unary IR.FUFloor a) >>= wholeToInt
      ("Num.round", [a]) -> emitVal IR.TF64 (IR.OF64Unary IR.FURint a) >>= wholeToInt
      _ -> error ("JitSSA numPrim: " ++ g)

    -- A whole float as an Int. For a NaN, and for anything past 64 bits, the
    -- machine conversion clamps (ARM64) or answers the least Int (x86-64) where
    -- the interpreter has an exact Int, so such a value must stop the kernel.
    -- v * v < 2^126 is |v| < 2^63, and false for a NaN. The add overflows only
    -- when that fails. No branch: Sol.Parallel shares out one-block kernels only.
    wholeToInt v = do
      square <- emitVal IR.TF64 (IR.OF64Bin IR.FMul v v)
      limit <- emitVal IR.TF64 (IR.OConstF64 (castDoubleToWord64 (2 ^^ (126 :: Int))))
      fits <- emitVal IR.TPred (IR.OF64Cmp IR.Lt square limit)
      outside <- emitVal IR.TPred (IR.ONot fits) >>= emitVal (IR.TRaw IR.W64) . IR.ORaw64OfPred
      top <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 maxBound)
      _ <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add outside top)
      (,JI) <$> emitVal (IR.TRaw IR.W64) (IR.ORaw64FromF64 v)

-- Compile a Sol helper/root variant into a SolJitIR Fn.
lowerVariantSSA :: SSALowerEnv -> VKey -> JTy -> IR.Fn
lowerVariantSSA le key@(n, ats) ret =
  let Just (ps, body) = M.lookup n (sleCl le)
      params = zip ps (map jtyToTy ats)
   in buildFn (mangleVSSA (slePre le) key) ps params (jtyToTy ret) $ \pvs -> do
        emitVoid IR.OSolFuelTick
        let env0 = M.fromList (zip ps (zip pvs ats))
        vt <- lowerExprSSA le S.empty env0 body
        vr <- coerceSSA vt ret
        finishBlock (IR.TRet vr)

-- Compile a Vec dual: params = extras ++ [acc] ++ [cols, idx].
lowerDualSSA :: SSALowerEnv -> IR.Name -> [Name] -> [JTy] -> Maybe (Name, JTy) -> Name -> Bool -> [JTy] -> Core -> JTy -> IR.Fn
lowerDualSSA le lab exPs exTys macc elemP scalar colTys body ret =
  let accParam = maybe [] (\(a, t) -> [(a, jtyToTy t)]) macc
      params = zip exPs (map jtyToTy exTys) ++ accParam ++ [("cols", IR.TAddr), ("idx", IR.TRaw IR.W64)]
      srcPs = map fst params
   in buildFn lab srcPs params (jtyToTy ret) $ \pvs -> do
        emitVoid IR.OSolFuelTick
        let nEx = length exTys
            exVs = take nEx pvs
            rest = drop nEx pvs
            (accEnv, rest2) = case (macc, rest) of
              (Just (a, t), va : r) -> ([(a, (va, t))], r)
              (_, r) -> ([], r)
            [colsV, idxV] = rest2
            env0 = M.fromList (zip exPs (zip exVs exTys) ++ accEnv)
            va = SSAVecAcc elemP scalar colTys colsV idxV
            le' = le {sleVec = Just va}
        vt <- lowerExprSSA le' (S.singleton elemP) env0 body
        vr <- coerceSSA vt ret
        finishBlock (IR.TRet vr)

-- ---------------------------------------------------------------------
-- Drivers in SolJitIR SSA
-- ---------------------------------------------------------------------

-- List driver: drv(fuel*, in*, n, out*/acc0)
driverListSSA :: IR.Name -> String -> IR.Name -> JTy -> JTy -> JTy -> IR.Fn
driverListSSA lab scheme root elemTy accTy retTy =
  let isFold = scheme == "foldl"
      p3Ty = if isFold then jtyToTy accTy else IR.TAddr
      resTy = if isFold then jtyToTy accTy else IR.TRaw IR.W64
      params = [("fuel", IR.TAddr), ("in", IR.TAddr), ("n", IR.TRaw IR.W64), ("p3", p3Ty)]
   in buildFn lab (map fst params) params resTy $ \[_, vIn, vN, vP3] -> do
        vZero <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 0)
        vOne <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 1)
        bLoop <- freshB
        bBody <- freshB
        bExit <- freshB
        vI <- freshV
        case scheme of
          "map" -> do
            finishBlock (IR.TBr bLoop [vZero])
            startBlock bLoop [(vI, IR.TRaw IR.W64)]
            vCond <- emitVal IR.TPred (IR.ORawCmp IR.Lt vI vN)
            finishBlock (IR.TCondBr vCond bBody [] bExit [])
            startBlock bBody []
            vX <- emitVal (jtyToTy elemTy) (IR.OLoadIdx (jtyToTy elemTy) vIn vI)
            let callee = IR.Callee root IR.Local [jtyToTy elemTy] (jtyToTy retTy)
            vRes <- emitVal (jtyToTy retTy) (IR.OCall callee [vX])
            emitVoid (IR.OStoreIdx (jtyToTy retTy) vP3 vI vRes)
            vINext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vI vOne)
            finishBlock (IR.TBr bLoop [vINext])
            startBlock bExit []
            finishBlock (IR.TRet vN)
          "filter" -> do
            vK <- freshV
            bKeep <- freshB
            bSkip <- freshB
            vKJoin <- freshV
            finishBlock (IR.TBr bLoop [vZero, vZero])
            startBlock bLoop [(vI, IR.TRaw IR.W64), (vK, IR.TRaw IR.W64)]
            vCond <- emitVal IR.TPred (IR.ORawCmp IR.Lt vI vN)
            finishBlock (IR.TCondBr vCond bBody [] bExit [])
            startBlock bBody []
            vX <- emitVal (jtyToTy elemTy) (IR.OLoadIdx (jtyToTy elemTy) vIn vI)
            let callee = IR.Callee root IR.Local [jtyToTy elemTy] (IR.TRaw IR.W64)
            vKeepW <- emitVal (IR.TRaw IR.W64) (IR.OCall callee [vX])
            vKeepP <- emitVal IR.TPred (IR.OPredOfRaw64 vKeepW)
            finishBlock (IR.TCondBr vKeepP bKeep [] bSkip [vK])
            startBlock bKeep []
            emitVoid (IR.OStoreIdx (jtyToTy elemTy) vP3 vK vX)
            vKNext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vK vOne)
            finishBlock (IR.TBr bSkip [vKNext])
            startBlock bSkip [(vKJoin, IR.TRaw IR.W64)]
            vINext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vI vOne)
            finishBlock (IR.TBr bLoop [vINext, vKJoin])
            startBlock bExit []
            finishBlock (IR.TRet vK)
          _ -> do
            -- foldl
            vAcc <- freshV
            finishBlock (IR.TBr bLoop [vZero, vP3])
            startBlock bLoop [(vI, IR.TRaw IR.W64), (vAcc, jtyToTy accTy)]
            vCond <- emitVal IR.TPred (IR.ORawCmp IR.Lt vI vN)
            finishBlock (IR.TCondBr vCond bBody [] bExit [])
            startBlock bBody []
            vX <- emitVal (jtyToTy elemTy) (IR.OLoadIdx (jtyToTy elemTy) vIn vI)
            let callee = IR.Callee root IR.Local [jtyToTy accTy, jtyToTy elemTy] (jtyToTy retTy)
            vRes <- emitVal (jtyToTy retTy) (IR.OCall callee [vAcc, vX])
            vAccNext <-
              if isF accTy && not (isF retTy)
                then emitVal IR.TF64 (IR.OF64FromRaw64 vRes)
                else pure vRes
            vINext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vI vOne)
            finishBlock (IR.TBr bLoop [vINext, vAccNext])
            startBlock bExit []
            finishBlock (IR.TRet vAcc)

-- Vec driver: drv(fuel*, extras*, cols**, n, out*/acc0)
driverVecSSA :: IR.Name -> String -> IR.Name -> [JTy] -> JTy -> JTy -> IR.Fn
driverVecSSA lab scheme dual exTys accTy retTy =
  let isFold = scheme == "vecfold"
      p4Ty = if isFold then jtyToTy accTy else IR.TAddr
      resTy = if isFold then jtyToTy accTy else IR.TRaw IR.W64
      params = [("fuel", IR.TAddr), ("extras", IR.TAddr), ("cols", IR.TAddr), ("n", IR.TRaw IR.W64), ("p4", p4Ty)]
   in buildFn lab (map fst params) params resTy $ \[_, vExtras, vCols, vN, vP4] -> do
        exVs <- forM (zip [0 ..] exTys) $ \(j, et) -> do
          vj <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 j)
          emitVal (jtyToTy et) (IR.OLoadIdx (jtyToTy et) vExtras vj)
        vZero <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 0)
        vOne <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 1)
        bLoop <- freshB
        bBody <- freshB
        bExit <- freshB
        vI <- freshV
        case scheme of
          "vecmap" -> do
            finishBlock (IR.TBr bLoop [vZero])
            startBlock bLoop [(vI, IR.TRaw IR.W64)]
            vCond <- emitVal IR.TPred (IR.ORawCmp IR.Lt vI vN)
            finishBlock (IR.TCondBr vCond bBody [] bExit [])
            startBlock bBody []
            let callee = IR.Callee dual IR.Local (map jtyToTy exTys ++ [IR.TAddr, IR.TRaw IR.W64]) (jtyToTy retTy)
            vRes <- emitVal (jtyToTy retTy) (IR.OCall callee (exVs ++ [vCols, vI]))
            emitVoid (IR.OStoreIdx (jtyToTy retTy) vP4 vI vRes)
            vINext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vI vOne)
            finishBlock (IR.TBr bLoop [vINext])
            startBlock bExit []
            finishBlock (IR.TRet vN)
          "vecfilter" -> do
            vK <- freshV
            bKeep <- freshB
            bSkip <- freshB
            vKJoin <- freshV
            finishBlock (IR.TBr bLoop [vZero, vZero])
            startBlock bLoop [(vI, IR.TRaw IR.W64), (vK, IR.TRaw IR.W64)]
            vCond <- emitVal IR.TPred (IR.ORawCmp IR.Lt vI vN)
            finishBlock (IR.TCondBr vCond bBody [] bExit [])
            startBlock bBody []
            let callee = IR.Callee dual IR.Local (map jtyToTy exTys ++ [IR.TAddr, IR.TRaw IR.W64]) (IR.TRaw IR.W64)
            vKeepW <- emitVal (IR.TRaw IR.W64) (IR.OCall callee (exVs ++ [vCols, vI]))
            vKeepP <- emitVal IR.TPred (IR.OPredOfRaw64 vKeepW)
            finishBlock (IR.TCondBr vKeepP bKeep [] bSkip [vK])
            startBlock bKeep []
            emitVoid (IR.OStoreIdx (IR.TRaw IR.W64) vP4 vK vI)
            vKNext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vK vOne)
            finishBlock (IR.TBr bSkip [vKNext])
            startBlock bSkip [(vKJoin, IR.TRaw IR.W64)]
            vINext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vI vOne)
            finishBlock (IR.TBr bLoop [vINext, vKJoin])
            startBlock bExit []
            finishBlock (IR.TRet vK)
          _ -> do
            -- vecfold
            vAcc <- freshV
            finishBlock (IR.TBr bLoop [vZero, vP4])
            startBlock bLoop [(vI, IR.TRaw IR.W64), (vAcc, jtyToTy accTy)]
            vCond <- emitVal IR.TPred (IR.ORawCmp IR.Lt vI vN)
            finishBlock (IR.TCondBr vCond bBody [] bExit [])
            startBlock bBody []
            let callee = IR.Callee dual IR.Local (map jtyToTy exTys ++ [jtyToTy accTy, IR.TAddr, IR.TRaw IR.W64]) (jtyToTy retTy)
            vRes <- emitVal (jtyToTy retTy) (IR.OCall callee (exVs ++ [vAcc, vCols, vI]))
            vAccNext <-
              if isF accTy && not (isF retTy)
                then emitVal IR.TF64 (IR.OF64FromRaw64 vRes)
                else pure vRes
            vINext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vI vOne)
            finishBlock (IR.TBr bLoop [vINext, vAccNext])
            startBlock bExit []
            finishBlock (IR.TRet vAcc)

-- VecMapR driver: drv(fuel*, extras*, cols**, n, outs**)
driverVecMapRSSA :: IR.Name -> [(IR.Name, JTy)] -> [JTy] -> IR.Fn
driverVecMapRSSA lab duals exTys =
  let params = [("fuel", IR.TAddr), ("extras", IR.TAddr), ("cols", IR.TAddr), ("n", IR.TRaw IR.W64), ("outs", IR.TAddr)]
   in buildFn lab (map fst params) params (IR.TRaw IR.W64) $ \[_, vExtras, vCols, vN, vOuts] -> do
        exVs <- forM (zip [0 ..] exTys) $ \(j, et) -> do
          vj <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 j)
          emitVal (jtyToTy et) (IR.OLoadIdx (jtyToTy et) vExtras vj)
        outVs <- forM (zip [0 ..] duals) $ \(j, _) -> do
          vj <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 j)
          emitVal IR.TAddr (IR.OLoadIdx IR.TAddr vOuts vj)
        vZero <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 0)
        vOne <- emitVal (IR.TRaw IR.W64) (IR.OConstRaw64 1)
        bLoop <- freshB
        bBody <- freshB
        bExit <- freshB
        vI <- freshV
        finishBlock (IR.TBr bLoop [vZero])
        startBlock bLoop [(vI, IR.TRaw IR.W64)]
        vCond <- emitVal IR.TPred (IR.ORawCmp IR.Lt vI vN)
        finishBlock (IR.TCondBr vCond bBody [] bExit [])
        startBlock bBody []
        forM_ (zip outVs duals) $ \(vOutCol, (dName, fty)) -> do
          let callee = IR.Callee dName IR.Local (map jtyToTy exTys ++ [IR.TAddr, IR.TRaw IR.W64]) (jtyToTy fty)
          vRes <- emitVal (jtyToTy fty) (IR.OCall callee (exVs ++ [vCols, vI]))
          emitVoid (IR.OStoreIdx (jtyToTy fty) vOutCol vI vRes)
        vINext <- emitVal (IR.TRaw IR.W64) (IR.OSolArith IR.Add vI vOne)
        finishBlock (IR.TBr bLoop [vINext])
        startBlock bExit []
        finishBlock (IR.TRet vN)
  where
    forM_ = flip mapM_

-- ---------------------------------------------------------------------
-- High-level verified program builders (matching Sol.HandJIT guards)
-- ---------------------------------------------------------------------

mkProgram :: [IR.Fn] -> Either String IR.Program
mkProgram fns =
  let prog = M.fromList [(IR.fnName f, f) | f <- fns]
   in prog <$ verifyProgramProfile IR.SolJitIR prog

buildListProgram :: BinderSigs -> String -> Prog -> String -> Name -> JTy -> JTy -> Either String (IR.Name, IR.Program, JTy, JTy)
buildListProgram checked sym prog scheme root elemTy accTy0 =
  case fmap prepClosure (gatherFns prog root) >>= checkAll of
    Nothing -> Left ("JitSSA: " ++ root ++ " is not in the compilable fragment")
    Just closure ->
      let Just (rootPs, _) = M.lookup root closure
          isFold = scheme == "foldl"
          stab acc n
            | n <= (0 :: Int) = Nothing
            | otherwise = do
                let rootArgs = if isFold then [acc, elemTy] else [elemTy]
                    rootTy sigs = do
                      (ps, body) <- M.lookup root closure
                      tyExpr sigs closure (M.fromList (zip ps rootArgs)) body
                (sigs, rt) <- inferSigs closure rootTy
                next <- if isFold then joinT acc rt else Just acc
                if next /= acc
                  then stab next (n - 1)
                  else Just (sigs, if isFold then acc else rt, rt)
       in case (length rootPs == (if isFold then 2 else 1), stab accTy0 3) of
            (False, _) -> Left ("JitSSA: arity mismatch for " ++ root)
            (_, Nothing) -> Left ("JitSSA: untypeable kernel " ++ root)
            (True, Just (sigs, accTy, retTy))
              | scheme == "filter" && retTy /= JT -> Left ("JitSSA: filter predicate must return a Bool")
              | retTy == JW -> Left ("JitSSA: JW result escapes")
              | otherwise ->
                  let rootKey = (root, if isFold then [accTy, elemTy] else [elemTy])
                      sigs' = M.insert rootKey retTy sigs
                      allKeys = nub (rootKey : M.keys sigs)
                      le = SSALowerEnv sigs' closure (sym ++ "_") Nothing
                      fns = [lowerVariantSSA le k (M.findWithDefault JI k sigs') | k <- allKeys]
                      drv = driverListSSA sym scheme (mangleVSSA (sym ++ "_") rootKey) elemTy accTy retTy
                   in do
                        validateSigs checked sigs'
                        irProg <- mkProgram (drv : fns)
                        pure (sym, irProg, accTy, retTy)

buildVecProgram :: BinderSigs -> String -> Prog -> String -> Name -> Bool -> [JTy] -> [JTy] -> JTy -> Either String (IR.Name, IR.Program, JTy, JTy)
buildVecProgram checked sym prog scheme root scalar colTys exTys accTy0 =
  case fmap prepClosure (gatherFns prog root) of
    Nothing -> Left ("JitSSA: gather failed for " ++ root)
    Just closure ->
      let ars = M.map (length . fst) closure
          Just (rootPs, rootBody) = M.lookup root closure
          helpers = M.delete root closure
          nEx = length exTys
          isFold = scheme == "vecfold"
          needed = nEx + (if isFold then 2 else 1)
          exPs = take nEx rootPs
          (accP, elemP) = case (scheme, drop nEx rootPs) of
            ("vecfold", [a, x]) -> (Just a, x)
            (_, [x]) -> (Nothing, x)
            _ -> (Nothing, "?")
          loadable = map (/= JW) colTys
          helpersOK = all (uncurry (jitOK ars)) (M.elems helpers)
          rootOK = length rootPs == needed && jitOKVec ars scalar loadable elemP (exPs ++ maybe [] pure accP) rootBody
          stab acc n
            | n <= (0 :: Int) = Nothing
            | otherwise = do
                let env0 = M.fromList (zip exPs exTys ++ maybe [] (\a -> [(a, acc)]) accP)
                    rootTy sigs = tyExprV sigs closure scalar colTys (S.singleton elemP) env0 rootBody
                (sigs, rt) <- inferSigs closure rootTy
                next <- if isFold then joinT acc rt else Just acc
                if next /= acc
                  then stab next (n - 1)
                  else Just (sigs, if isFold then acc else rt, rt)
       in if not (helpersOK && rootOK)
            then Left ("JitSSA: vec kernel " ++ root ++ " failed fragment guard")
            else case stab accTy0 3 of
              Nothing -> Left ("JitSSA: untypeable vec kernel " ++ root)
              Just (sigs, accTy, retTy)
                | scheme == "vecfilter" && retTy /= JT -> Left ("JitSSA: vecfilter must return a Bool")
                | retTy == JW -> Left ("JitSSA: JW result escapes")
                | otherwise ->
                    let le = SSALowerEnv sigs helpers (sym ++ "_") Nothing
                        fns = [lowerVariantSSA le k (M.findWithDefault JI k sigs) | k <- nub (M.keys sigs)]
                        dualLab = sym ++ "_f"
                        dual = lowerDualSSA le dualLab exPs exTys (fmap (,accTy) accP) elemP scalar colTys rootBody retTy
                        drv = driverVecSSA sym scheme dualLab exTys accTy retTy
                     in do
                          validateSigs checked (M.insert (root, exTys ++ [accTy | isFold] ++ [elementTy scalar colTys]) retTy sigs)
                          irProg <- mkProgram (drv : dual : fns)
                          pure (sym, irProg, accTy, retTy)

buildVecMapRProgram :: BinderSigs -> String -> Prog -> Name -> Bool -> [JTy] -> [JTy] -> Either String (IR.Name, IR.Program, Int, [JTy])
buildVecMapRProgram checked sym prog root scalar colTys exTys =
  case fmap prepClosure (gatherFns prog root) of
    Nothing -> Left ("JitSSA: gather failed for " ++ root)
    Just closure ->
      let ars = M.map (length . fst) closure
          Just (rootPs, rootBody) = M.lookup root closure
          helpers = M.delete root closure
          nEx = length exTys
          loadable = map (/= JW) colTys
       in case splitMkR rootBody of
            Just (lets, tid, var, fs)
              | length rootPs == nEx + 1,
                let k = length fs,
                k >= 1 && k <= 8,
                var == (if tid >= 100 then k else 0),
                exPs <- take nEx rootPs,
                elemP <- last rootPs,
                fbodies <- [foldr (\(x, v) b -> CLet x v b) f lets | f <- fs],
                all (uncurry (jitOK ars)) (M.elems helpers),
                all (jitOKVec ars scalar loadable elemP exPs) fbodies ->
                  let env0 = M.fromList (zip exPs exTys)
                      inferF fb = inferSigs closure (\sigs -> tyExprV sigs closure scalar colTys (S.singleton elemP) env0 fb)
                   in case mapM inferF fbodies of
                        Just rs
                          | all ((`elem` [JI, JD, JT]) . snd) rs ->
                              let ftys = map snd rs
                                  sigsAll = M.unions (map fst rs)
                                  le = SSALowerEnv sigsAll helpers (sym ++ "_") Nothing
                                  fns = [lowerVariantSSA le k' (M.findWithDefault JI k' sigsAll) | k' <- nub (M.keys sigsAll)]
                                  labs = [sym ++ "_f" ++ show j | j <- [0 .. length fs - 1]]
                                  duals = [lowerDualSSA le lab exPs exTys Nothing elemP scalar colTys fb fty | (lab, fb, fty) <- zip3 labs fbodies ftys]
                                  drv = driverVecMapRSSA sym (zip labs ftys) exTys
                               in do
                                    validateSigs checked (M.insert (root, exTys ++ [elementTy scalar colTys]) JB sigsAll)
                                    irProg <- mkProgram (drv : duals ++ fns)
                                    pure (sym, irProg, tid, ftys)
                        _ -> Left ("JitSSA: vecmapr fields untypeable for " ++ root)
            _ -> Left ("JitSSA: vecmapr shape guard failed for " ++ root)
