{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}

-- Infer.Operators — post-solve operator resolution, polymorphic equality float checks,
-- and vector layout evidence propagation.
module Infer.Operators
  ( carrierReps,
    headCon,
    checkEqInstances,
    checkMailboxTypes,
    resolveSites,
    layoutParam,
    prepareVectorEvidence,
  )
where

import Control.Monad (foldM, forM, forM_, unless, when)
import Control.Monad.State.Strict (gets, modify)
import qualified Data.IntMap.Strict as IM
import qualified Data.List
import Data.List (nub, stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import Compiler.VectorLayout
import qualified Diagnostic.Syntax as Diag
import Frontend.Syntax
import Struct (Sigs)
import Ownership.Shape (handleTypes)
import Type.Syntax
import Infer.State
import Infer.Elaboration
import Infer.Pretty
import Infer.Unify

-- unification may have rebound a carrier var to another var (which then
-- became the representative) — the check must be against zonked reps
carrierReps :: I (IM.IntMap Carrier)
carrierReps = do
  cs <- gets iCarriers
  fmap IM.fromList . forM (IM.toList cs) $ \(v, pn) ->
    zonk (TV v) >>= \case
      TV r -> pure (r, pn)
      _ -> pure (v, pn)

-- ---- post-solve operator resolution -----------------------------------------


-- head type constructor: Matrix -> "Matrix", Grid a b -> "Grid"
headCon :: Type -> Maybe Name
headCon (TC n) = Just n
headCon (TAp f _) = headCon f
headCon _ = Nothing

-- the operator globals implementing `op` for type `tyName`: every
-- `<Struct>.<op>` whose FIRST parameter is that type. The caller resolves
-- only a unique match: several candidates are a compile error, never a
-- silent choice (picking the first by name let a structure rename change
-- arithmetic). Candidates whose second parameter is also `tyName` are the
-- same-type implementations and are preferred over mixed ones such as
-- `V2 -> Int -> V2`, because that is what the site's types say.
namedOpTargets :: TEnv -> Name -> Name -> [Name]
namedOpTargets env tyName op =
  let picked = case filter sameType cands of
        [] -> cands
        same -> same
      userDefined = filter (not . ("$enum." `Data.List.isPrefixOf`)) picked
   in if null userDefined then picked else userDefined
  where
    cands = Data.List.sort [g | (g, Forall _ _ t) <- M.toList env, isOpNamed g, firstArgIs t]
    isOpNamed g = ("." ++ op) `Data.List.isSuffixOf` g
    firstArgIs (TFn a _) = headCon a == Just tyName
    firstArgIs _ = False
    sameType g = case M.lookup g env of
      Just (Forall _ _ (TFn _ (TFn b _))) -> headCon b == Just tyName
      _ -> False

-- the two-typed form: every `<Struct>.<op>` whose first AND second
-- parameters are the given types (Matrix * Vector, Int * Vector)
namedOpTargets2 :: TEnv -> Name -> Name -> Name -> [(Name, Scheme)]
namedOpTargets2 env tyA tyB op =
  [ (g, sc)
    | g <- Data.List.sort [g | (g, Forall _ _ t) <- M.toList env, ("." ++ op) `Data.List.isSuffixOf` g, argsAre t],
      Just sc <- [M.lookup g env]
  ]
  where
    argsAre (TFn a (TFn b _)) = headCon a == Just tyA && headCon b == Just tyB
    argsAre _ = False

ambiguousOp :: Name -> String -> [Name] -> String
ambiguousOp op at gs =
  "(" ++ op ++ ") is ambiguous for " ++ at ++ ": " ++ Data.List.intercalate ", " gs
    ++ " all implement it -- keep one in scope or call the one you mean by name"

-- A polymorphic `==` instantiated at a float-holding type (v1.0 semantics
-- §5): the runtime's structural equality follows a raw float as a pointer.
-- `==` at a known type is refused where it is written; at a type variable it
-- cannot be, so the requirement travels with the function's type. Each site
-- whose operand type holds variables marks those variables' positions in its
-- owner's type; a call of that owner whose instantiation puts a float-holding
-- type at such a position is refused at the call, and one that puts another
-- variable there passes the requirement to the caller (decided 27 Nov 2026).
checkEqInstances :: I ()
checkEqInstances = do
  eqNeeds <- gets iEqNeeds
  byType <- gets iTypeConstructors
  checkNeeds eqNeeds $ \held ->
    if mentionsFloat held || floatOutsideRawField byType held then Just (\f pt -> "(==) in " ++ f ++ " reaches " ++ pt ++ " here: structural equality is tid-directed and floats are raw bits -- compare the float fields individually with F64.==/F32.== (v1)")
    else if holdsFunction held then Just (\f pt -> "`==` in `" ++ f ++ "` reaches `" ++ pt ++ "` here, which holds a function. " ++ noFunctionEquality)
    else Nothing
  -- Rendering has the same hazard as (==): a polymorphic `show x = "{x}"`
  -- applied to 1.5 or (1, 1.5) used to reach the tid-directed render and
  -- crash with SIGSEGV (V1-CONFORMANCE-AND-DEFECTS §4). Refusing it the way
  -- (==) is refused keeps one rule for both; typed per-type renderers
  -- would be the alternative, and they need the implicit Show that Q2
  -- leaves out of 1.0.
  strNeeds <- gets iStrNeeds
  byStr <- gets iTypeConstructors
  checkNeeds strNeeds $ \held ->
    if mentionsFloat held || floatOutsideRawField byStr held then Just (\f pt -> "str/print in " ++ f ++ " reaches " ++ pt ++ " here: render is tid-directed and floats are raw bits -- format float fields individually with F64.str/F32.str (v1)") else Nothing

-- why `==` on a function is refused, in one place for the direct comparison
-- and for the one a polymorphic definition reaches
noFunctionEquality :: String
noFunctionEquality = "I can't compare functions: two functions that do the same thing are still two values, so `==` could only say whether they are the same one. Compare what they answer, or give each a tag and compare the tags."

-- A polymorphic definition that uses `==` or renders its argument leaves the
-- question to its callers. `judge` says of the type a caller puts there
-- whether it is refused, and with what words (the owner and the type shown).
checkNeeds :: [(Name, Type)] -> (Type -> Maybe (Name -> String -> String)) -> I ()
checkNeeds needs0 judge = do
  insts <- gets iEqInstances
  -- each definition's own body type, in the same variables as its sites
  types <- gets iDefTypes >>= traverse zonk
  byType <- gets iTypeConstructors
  needs <- mapM (\(o, t) -> (,) o <$> zonk t) needs0
  let varsOf t = S.toList (fst (ftv t))
      paths v ty = go [] ty
        where
          go p = \case
            TV w | w == v -> [reverse p]
            TAp a b -> go (Left 0 : p) a ++ go (Left 1 : p) b
            TFn a b -> go (Left 0 : p) a ++ go (Left 1 : p) b
            TTupT ts -> concat [go (Left i : p) u | (i, u) <- zip [0 :: Int ..] ts]
            TLayout u -> go (Left 0 : p) u
            TRec r -> rowGo p r
            _ -> []
          -- a field is found by its label: a row is a chain in whatever order
          -- its fields were met, and a caller's record may hold more of them,
          -- so a place counted along the chain named another field there
          rowGo p = \case
            RExt l u r -> go (Right l : p) u ++ rowGo p r
            _ -> []
      at ty [] = Just ty
      at ty (step : rest) = case (ty, step) of
        (TAp a _, Left 0) -> at a rest
        (TAp _ b, Left 1) -> at b rest
        (TFn a _, Left 0) -> at a rest
        (TFn _ b, Left 1) -> at b rest
        (TTupT ts, Left i) | i < length ts -> at (ts !! i) rest
        (TLayout u, Left 0) -> at u rest
        (TRec r, Right l) -> case [u | (m, u) <- rowList r, m == l] of (u : _) -> at u rest; [] -> Nothing
        _ -> Nothing
      rowList = \case RExt l u r -> (l, u) : rowList r; _ -> []
      -- (function, path in its type) pairs that must not hold a float
      start = S.fromList [(o, p) | (o, t) <- needs, Just ft <- [M.lookup o types], v <- varsOf t, p <- paths v ft]
      -- one report per call, however many positions of its type reach `==`
      loop _ _ [] = pure ()
      loop seen reported ((f, p) : rest) = do
        (extra, reported') <- foldM (\(acc, rep) (owner, it0, here) -> do
          it <- zonk it0
          case at it p of
            Nothing -> pure (acc, rep)
            Just held
              | Just message <- judge held ->
                  if S.member (f, owner, here) rep then pure (acc, rep) else do
                    pt <- prettyT held
                    old <- gets iHere
                    oldOwner <- gets iCurrentOwner
                    modify (\st -> st {iHere = here, iCurrentOwner = owner})
                    report (message f pt)
                    modify (\st -> st {iHere = old, iCurrentOwner = oldOwner})
                    pure (acc, S.insert (f, owner, here) rep)
              | otherwise -> pure (acc ++ [(g, q) | Just g <- [owner], Just gt <- [M.lookup g types], v <- varsOf held, q <- paths v gt], rep))
          ([], reported) (M.findWithDefault [] f insts)
        let new = [x | x <- extra, not (S.member x seen)]
        loop (foldr S.insert seen new) reported' (new ++ rest)
  loop start S.empty (S.toList start)

-- A `Self` is the running actor's own mailbox, so no message may carry one
-- (typed actors proposal, section 5). Every handle is made, sent to or received
-- from through a polymorphic name, and the uses of those are recorded: each is
-- refused when its final type has a mailbox whose messages hold a `Self`.
-- A closure's captures are not in its type, so a message that is a function is
-- not looked into; receiving on another actor's mailbox still ends the program.
checkMailboxTypes :: I ()
checkMailboxTypes = do
  uses <- gets iEqInstances
  byType <- gets iTypeConstructors
  transfers <- gets iTransfers
  forM_ (reverse transfers) $ \(owner,here,arg,cs) -> do
    t <- zonk arg
    when (hasClosure byType S.empty t) $ do
      bad <- captured byType cs
      forM_ bad $ \name -> do
        old <- gets iHere
        oldOwner <- gets iCurrentOwner
        modify (\st -> st {iHere=here,iCurrentOwner=owner})
        report ("actor closure captures " ++ name ++ " holding a Self; bind T.address self before crossing the actor boundary")
        modify (\st -> st {iHere=old,iCurrentOwner=oldOwner})
  forM_ [(n, use) | (n, us) <- M.toList uses, use@(_, t, _) <- reverse us, hasMailbox t] $ \(n, (owner, t0, here)) -> do
    t <- zonk t0
    case [m | m <- mailboxes t, holdsSelf byType S.empty m] of
      [] -> pure ()
      m : _ -> do
        pm <- prettyT m
        old <- gets iHere
        oldOwner <- gets iCurrentOwner
        modify (\st -> st {iHere = here, iCurrentOwner = owner})
        report ("use of " ++ takeWhile (/= '@') n ++ ": the message type " ++ pm ++ " holds a Self, which is its actor's own mailbox and may not be sent: send its address, T.address self")
        modify (\st -> st {iHere = old, iCurrentOwner = oldOwner})
  where
    hasClosure table seen ty = case ty of
      TFn {} -> True
      TAp (TC h) _ | h `elem` handleTypes -> False
      TAp a b -> nested a || nested b
      TTupT fields -> any nested fields
      TRec r -> any nested (row r)
      TC n | S.notMember n seen -> any (hasClosure table (S.insert n seen))
        (concatMap fieldsOf (M.findWithDefault [] n table))
      _ -> False
      where nested = hasClosure table seen
    captured _ [] = pure Nothing
    captured table (Capture name ty deps : rest) = do
      t <- zonk ty
      -- The domain of a worker describes its fresh argument, not a captured value.
      found <- case t of
        TFn {} -> captured table deps
        _ | holdsSelf table S.empty t -> pure (Just name)
          | hasClosure table S.empty t -> captured table deps
          | otherwise -> pure Nothing
      case found of Just _ -> pure found; Nothing -> captured table rest
    hasMailbox = not . null . mailboxes
    mailboxes t = [a | TAp (TC h) a <- subterms t, h `elem` handleTypes]
    subterms t = t : case t of
      TAp a b -> subterms a ++ subterms b
      TFn a b -> subterms a ++ subterms b
      TTupT ts -> concatMap subterms ts
      TLayout u -> subterms u
      TRec r -> row r
      _ -> []
    row = \case RExt _ u r -> subterms u ++ row r; _ -> []
    holdsSelf byType seen t = any here' (subterms t)
      where
        here' = \case
          TAp (TC "Self") _ -> True
          TC n | not (S.member n seen) -> any (holdsSelf byType (S.insert n seen)) (concatMap fieldsOf (M.findWithDefault [] n byType))
          _ -> False
    -- a constructor's argument types: its result is the type itself
    fieldsOf = \case TFn a b -> a : fieldsOf b; _ -> []

-- decide every site once the substitution is final
resolveSites :: IProf -> Sigs -> TEnv -> I (IM.IntMap OpTarget)
resolveSites prof sigs env = do
  sites <- gets iSites
  numeric <- IM.traverseWithKey (resolveSiteAt prof sigs env) (IM.filter (\(op, _) -> not ("vec-" `Data.List.isPrefixOf` op)) sites)
  layouts <- IM.traverseWithKey (resolveSiteAt prof sigs env) (IM.filter (\(op, _) -> "vec-" `Data.List.isPrefixOf` op) sites)
  pure (IM.union numeric layouts)

layoutParam :: Name -> Int -> Name
layoutParam n i = layoutParameterName (LayoutSlot n i)

layoutElement :: Name -> Type -> Maybe Type
layoutElement "vec-value:Vector.Lin.new" (TFn _ (TAp (TC "VectorLin") a)) = Just a
layoutElement "vec-value:Vector.Lin.fromList" (TFn _ (TAp (TC "VectorLin") a)) = Just a
layoutElement "vec-value:Vector.Lin.map" (TFn (TFn a b) _) | a /= b = Just b
layoutElement _ _ = Nothing

unresolvedLayout :: Type -> Bool
unresolvedLayout t = let (vs,rs) = ftv t in not (S.null vs && S.null rs)

prepareVectorEvidence :: [(Name,[SPat],[SGuard],SExpr)] -> I ()
prepareVectorEvidence binds = do
  let owned = IM.fromList [(k,n) | (n,_,gs,b) <- binds, e <- b : [x | gd <- gs, x <- case gd of GBool x -> [x]; GPat _ x -> [x]], k <- markerIds e]
  local <- gets iVecOwners
  let owners = IM.union local owned
  modify (\st -> st {iVecOwners=owners})
  stabilize owners (0 :: Int)
  where
    stabilize owned round' = do
      old <- gets iVecPlans
      sites <- gets iSites
      defs <- gets iDefTypes
      refs <- IM.traverseWithKey (\_ (op,t0) -> case stripPrefix "vec-reference:" op of
        Just n | Just reqs@(_:_) <- M.lookup n old, Just fn <- M.lookup n defs -> do
          fn' <- zonk fn
          reqs' <- mapM zonk reqs
          joint <- generalize M.empty (TTupT (fn':reqs'))
          instanceTypes <- instantiate joint
          case instanceTypes of
            TTupT (inst:es) -> do
              unify ("vector layout call to " ++ n) inst t0
              mapM zonk es
            _ -> pure []
        _ -> pure []) sites
      entries <- forM (IM.toList sites) $ \(k,(op,t0)) -> do
        t <- zonk t0
        let direct = maybe [] pure (layoutElement op t)
        required <- mapM zonk (direct ++ IM.findWithDefault [] k refs)
        pure (k,filter unresolvedLayout required)
      -- An entry point has no caller from which to receive evidence.
      -- Likewise a hidden type absent from the binding's public type is
      -- ambiguous; allowing it would let raw floats masquerade as pointers.
      -- Neither is a caller's to answer: handed on, a hidden type would come
      -- back from every call as a new unknown, and no round would be the last.
      asked <- forM (M.toList $ M.map nub $ M.fromListWith (++) [(n,es) | (k,es) <- entries, not (null es), Just n <- [IM.lookup k owned]]) $ \(n,es) -> do
        fn <- maybe freshT zonk (M.lookup n defs)
        let (fv,fr) = ftv fn
            public e = let (v,r) = ftv e in n `notElem` ["main","machineMain","machineInterrupt"] && v `S.isSubsetOf` fv && r `S.isSubsetOf` fr
        pure (n, Data.List.partition public es)
      let plans = M.fromList [(n,es) | (n,(es@(_:_),_)) <- asked]
      modify (\st -> st { iVecPlans=plans, iVecRefs=refs })
      if plans == old then
        forM_ asked $ \(n,(_,hidden)) -> unless (null hidden) $
          reportIn n Diag.InferenceError "vector output layout is ambiguous at this entry; give its element a concrete type"
      -- A wrapper chain can be as long as the program. Bound the solver
      -- by its graph size rather than imposing a 32-helper language limit.
      else if round' >= IM.size sites + M.size defs then report "vector layout requirements did not converge" else stabilize owned (round'+1)
    markerIds = \case
      SApp (SVar op) a | Just rest <- stripPrefix markerPrefix op, (digits,'#':_) <- break (=='#') rest -> read digits : markerIds a
      SMark _ a -> markerIds a
      SApp a b -> markerIds a ++ markerIds b
      SLam _ b -> markerIds b
      SBlock ss b -> concatMap stmt ss ++ markerIds b
      SCase a bs -> markerIds a ++ concatMap (markerIds . snd) bs
      SBin _ a b -> markerIds a ++ markerIds b
      SUnary _ a -> markerIds a
      SProj a _ -> markerIds a
      SRec fs -> concatMap (markerIds . snd) fs
      SUpd a fs -> markerIds a ++ concatMap (markerIds . snd) fs
      STup es -> concatMap markerIds es
      SList es -> concatMap markerIds es
      SStrI ss -> concat [markerIds a | SegExpr a <- ss]
      SDelay a -> markerIds a
      SForce a -> markerIds a
      _ -> []
    stmt (SBind _ _ a) = markerIds a
    stmt (SBindPat _ a) = markerIds a
    stmt (SUnit a) = markerIds a

-- Helpers

resolveSiteAt :: IProf -> Sigs -> TEnv -> Int -> (Name, Type) -> I OpTarget
resolveSiteAt prof sigs env k payload = do
  old <- gets iHere
  owner <- gets iCurrentOwner
  marks <- gets iSiteMarks
  owners <- gets iSiteOwners
  modify (\st -> st {iHere = IM.findWithDefault Nothing k marks, iCurrentOwner = IM.findWithDefault Nothing k owners})
  target <- resolveSitePayload prof sigs env k payload
  modify (\st -> st {iHere = old, iCurrentOwner = owner})
  pure target

resolveSitePayload :: IProf -> Sigs -> TEnv -> Int -> (Name, Type) -> I OpTarget
resolveSitePayload prof sigs env k (op, t0) = do
  pairs <- gets iPairs
  case IM.lookup k pairs of
    Nothing -> resolveWithCarrier prof sigs env k op t0
    Just (ta0, tb0) -> do
      ta <- zonk ta0
      tb <- zonk tb0
      case (headCon ta, headCon tb) of
        (Just ca, Just cb)
          | [(g, sc)] <- namedOpTargets2 env ca cb op -> do
              ft <- instantiate sc
              unify ("(" ++ op ++ ") at " ++ g) ft (TFn ta (TFn tb t0))
              pure (OpGlobal g)
          | gs@(_ : _ : _) <- namedOpTargets2 env ca cb op ->
              OpPrim op <$ report (ambiguousOp op (if ca == cb then ca else ca ++ " and " ++ cb) (map fst gs))
        _ -> do
          -- no two-typed operator: the ordinary same-type site
          unify ("(" ++ op ++ ")") ta t0
          unify ("(" ++ op ++ ")") tb t0
          resolveWithCarrier prof sigs env k op t0

resolveWithCarrier :: IProf -> Sigs -> TEnv -> Int -> Name -> Type -> I OpTarget
resolveWithCarrier prof sigs env k op t0 = do
  witness <- gets (IM.lookup k . iCarrierChoices)
  case witness of
    Just c -> pure (OpProj (carrierParameter c) op)
    Nothing -> resolveOrdinarySite prof sigs env k op t0

resolveOrdinarySite :: IProf -> Sigs -> TEnv -> Int -> Name -> Type -> I OpTarget
resolveOrdinarySite prof sigs env k op t0 = do
  t <- zonk t0
  when (t == tI32 && M.notMember "I32.ofInt" (ipBuiltins prof)) $
    report "I32 requires a native Base or Builtin target; this profile has no I32 runtime"
  if "enum-value:" `Data.List.isPrefixOf` op
    then resolveEnumSite env op t
    else if any (`Data.List.isPrefixOf` op) ["vec-reference:", "vec-declared:", "vec-value:"]
      then resolveVecSite k op t
      else if op `elem` ["==", "!="]
        then resolveEqSite op t
        else if op == "keyedfold!"
          then pure $ case t of
            TC "Int" -> OpPrim "mapLinInts"
            TC "String" -> OpPrim "mapLinStrings"
            _ -> OpPrim ""
          else if op == "str!"
            then resolveStrSite t
          else if op == "strvalue!"
            then resolveStrValueSite t
            else if op == "neg"
              then resolveNegSite sigs env t
              else resolveBinaryOpSite sigs env op t

resolveEnumSite :: TEnv -> Name -> Type -> I OpTarget
resolveEnumSite env op t =
  let fullName = drop (length "enum-value:") op
      opSuffix = drop (length "Enum.") fullName
      mEnumTy = case (fullName, t) of
        ("Enum.toInt", TFn et _) -> Just et
        ("Enum.count", TFn et _) -> Just et
        ("Enum.succ", TFn et _) -> Just et
        ("Enum.pred", TFn et _) -> Just et
        ("Enum.ofInt", TFn _ (TAp (TC "Option") et)) -> Just et
        ("Enum.all", TAp (TC "List") et) -> Just et
        _ -> Nothing
   in case mEnumTy >>= headCon of
        Just tn
          | let target = "$enum." ++ tn ++ "." ++ opSuffix,
            M.member target env ->
              pure (OpGlobal target)
        _ -> do
          p <- prettyT (maybe t id mEnumTy)
          OpPrim "" <$ report (fullName ++ " requires a concrete payload-free ADT, got " ++ p)

resolveVecSite :: Int -> Name -> Type -> I OpTarget
resolveVecSite k op t
  | "vec-reference:" `Data.List.isPrefixOf` op = do
      requirements <- gets (IM.findWithDefault [] k . iVecRefs)
      OpDictionary (drop (length "vec-reference:") op) <$> mapM (vectorEvidence k) requirements
  | "vec-declared:" `Data.List.isPrefixOf` op = do
      let spec = drop (length "vec-declared:") op
          fields = case t of TTupT xs -> xs; _ -> [t]
      forM_ (zip spec fields) $ \(c, ft) ->
        when (c == 'b' && (mentionsFloat ft || unresolvedLayoutType ft)) $
          report "Vector.Lin.newAs: boxed columns require a known non-float element type"
      pure (OpDeclaredVector (StaticLayout t spec))
  | otherwise = case (drop (length "vec-value:") op, t) of
      ("Vector.Lin.new", TFn _ (TAp (TC "VectorLin") el)) -> vectorSiteLayout k "Vector.Lin.new" el
      ("Vector.Lin.fromList", TFn _ (TAp (TC "VectorLin") el)) -> vectorSiteLayout k "Vector.Lin.fromList" el
      -- the same element type in and out keeps the plain map (and its
      -- in-place record kernel); compared in canonical form, since a
      -- record's row is a chain in whatever order its fields were met,
      -- and `{ x = p.x + p.vx, y = .. }` built a row in another order
      -- than the declared type -- read as type-changing, it went to
      -- Vector.mapAs and no kernel ever saw it (found 2026-10-16).  The
      -- two are canonicalized TOGETHER: each alone, two distinct type
      -- variables both become t0, and a generic `convert f v` read as
      -- unchanged (tests/base/veclimits.fpr caught that)
      ("Vector.Lin.map", TFn (TFn a b) _)
        | canonicalType (TTupT [a, b]) == canonicalType (TTupT [b, b]) -> pure (OpPrim "")
        | otherwise -> vectorSiteLayout k "Vector.Lin.map" b
      _ -> OpPrim "" <$ report "Vector: cannot determine the element layout"

resolveEqSite :: Name -> Type -> I OpTarget
resolveEqSite op t = case t of
  -- IEEE compare prims (NaN /= NaN, -0.0 == 0.0); every other
  -- type keeps the generic shallow veq EXACTLY as before --
  -- including type variables: polymorphic == must not be
  -- defaulted to Int, and a poly == reached with raw float
  -- bits is the documented shallow-honesty hazard, not a
  -- resolver decision.
  TC "F64" -> pure (OpPrim ("F64." ++ op))
  TC "F32" -> pure (OpPrim ("F32." ++ op))
  TC "I64" -> pure (OpPrim ("I64." ++ op))
  TC "I32" -> pure (OpPrim ("I32." ++ op))
  _ -> do
    -- a float inside a structure is raw bits to the runtime's
    -- tid-directed comparison (veq), which follows it as a
    -- pointer: refused at a known type, as str/print are
    -- (v1.0 semantics §5, decided 26 Nov 2026). A float field the
    -- nominal type declares F64/F32 is in the raw-field mask and
    -- compares by IEEE, so it stays allowed.
    byType <- gets iTypeConstructors
    if holdsFunction t
      then do
        p <- prettyT t
        OpPrim op <$ report ("`" ++ op ++ "` on `" ++ p ++ "`. " ++ noFunctionEquality)
    else if mentionsFloat t || floatOutsideRawField byType t
      then do
        p <- prettyT t
        OpPrim op <$ report ("(" ++ op ++ ") on " ++ p ++ ": structural equality is tid-directed and floats are raw bits -- compare the float fields individually with F64.==/F32.== (v1)")
      else do
        -- a type variable here is decided by the callers: remember it
        owner <- gets iCurrentOwner
        case owner of
          Just o | not (S.null (fst (ftv t))) -> modify (\st -> st {iEqNeeds = (o, t) : iEqNeeds st})
          _ -> pure ()
        pure (OpPrim op)

resolveStrSite :: Type -> I OpTarget
resolveStrSite t = case t of
  -- the str/print/interpolation guard: bare floats render via
  -- their prims; a float INSIDE a structure would reach the
  -- tid-directed render as raw bits and be dereferenced as a
  -- header -- refused with the restriction named, instead of
  -- printed wrong.  OpPrim "" means "strip the marker".
  TC "F64" -> pure (OpPrim "F64.str")
  TC "F32" -> pure (OpPrim "F32.str")
  TC "I64" -> pure (OpPrim "I64.str")
  TC "I32" -> pure (OpPrim "I32.str")
  _ -> do
    -- a nominal type hides its fields from mentionsFloat: `Q =
    -- Type (Q (List F64) Int)` is TC "Q".  A field the definition
    -- names F64/F32 is in the raw-field mask (C6 stage 3a) and
    -- renders; a float anywhere else (a `List F64` field, a type
    -- parameter instantiated at F64) would not, so it is refused.
    byType <- gets iTypeConstructors
    if mentionsFloat t || floatOutsideRawField byType t
      then do
        p <- prettyT t
        OpPrim "" <$ report ("str/print of " ++ p ++ ": render is tid-directed and floats are raw bits -- format float fields individually with F64.str/F32.str (v1)")
      else do
        -- a type variable here is decided by the callers, as for (==):
        -- remember it, and checkEqInstances follows it to each call
        owner <- gets iCurrentOwner
        case owner of
          Just o | not (S.null (fst (ftv t))) -> modify (\st -> st {iStrNeeds = (o, t) : iStrNeeds st})
          _ -> pure ()
        pure (OpPrim "")

-- `str` or `print` as a value: nothing can route a float through F64.str,
-- so any float the argument type holds is refused, a bare one included
resolveStrValueSite :: Type -> I OpTarget
resolveStrValueSite t = do
  byType <- gets iTypeConstructors
  if mentionsFloat t || floatOutsideRawField byType t
    then do
      p <- prettyT t
      OpPrim "" <$ report ("str/print passed as a value at " ++ p ++ ": render is tid-directed and floats are raw bits -- pass F64.str/F32.str, or (fn x -> str x) for a bare float (v1)")
    else do
      owner <- gets iCurrentOwner
      case owner of
        Just o | not (S.null (fst (ftv t))) -> modify (\st -> st {iStrNeeds = (o, t) : iStrNeeds st})
        _ -> pure ()
      pure (OpPrim "")

resolveNegSite :: Sigs -> TEnv -> Type -> I OpTarget
resolveNegSite sigs env t = case t of
  TC "Int" -> pure (OpPrim "neg")
  TC "F64" -> pure (OpPrim "F64.neg")
  TC "F32" -> pure (OpPrim "F32.neg")
  TC "I64" -> pure (OpPrim "I64.neg")
  TC "I32" -> pure (OpPrim "I32.neg")
  TV v -> do
    carriers <- carrierReps
    case IM.lookup v carriers of
      Just (Carrier pn sg _)
        | "neg" `elem` maybe [] (map fst) (M.lookup sg sigs) -> pure (OpProj pn "neg")
        | otherwise ->
            OpPrim "neg" <$ report ("unary (-) used at carrier of sig " ++ sg ++ ", which lacks `neg`")
      Nothing -> do
        unify "numeric default" (TV v) tInt
        pure (OpPrim "neg")
  other
    | Just tn <- headCon other,
      [g] <- namedOpTargets env tn "neg" ->
        pure (OpGlobal g)
    | Just tn <- headCon other,
      gs@(_ : _ : _) <- namedOpTargets env tn "neg" ->
        OpPrim "neg" <$ report (ambiguousOp "neg" tn gs)
  other -> do
    p <- prettyT other
    OpPrim "neg" <$ report ("unary (-) is not defined for " ++ p)

resolveBinaryOpSite :: Sigs -> TEnv -> Name -> Type -> I OpTarget
resolveBinaryOpSite sigs env op t = case t of
  -- % and ^ have no opcode: they are the prelude's Int.mod / Int.pow
  -- (every backend sees an ordinary call; the JIT inlines it)
  TC "Int" | op == "%" -> pure (OpGlobal "Int.mod")
           | op == "^" -> pure (OpGlobal "Int.pow")
           | otherwise -> pure (OpPrim op)
  TC "F64" | op == "^" -> pure (OpPrim "F64.pow")
           | op == "%" -> OpPrim op <$ report "(%) is not defined for F64 (Int/Numeric has it)"
           | otherwise -> pure (OpPrim ("F64." ++ op))
  TC "F32" | op `elem` ["%", "^"] -> OpPrim op <$ report ("(" ++ op ++ ") is not defined for F32")
           | otherwise -> pure (OpPrim ("F32." ++ op))
  -- % is floored modulo, matching Int and Math.mod (I64.rem / I32.rem are truncated)
  TC "I64" | op == "%" -> pure (OpPrim "I64.mod")
           | op == "^" -> OpPrim op <$ report "(^) is not defined for I64"
           | otherwise -> pure (OpPrim ("I64." ++ op))
  TC "I32" | op == "%" -> pure (OpPrim "I32.mod")
           | op == "^" -> OpPrim op <$ report "(^) is not defined for I32"
           | otherwise -> pure (OpPrim ("I32." ++ op))
  TC "String"
    | op == "+" -> pure (OpGlobal "String.+")
    -- byte order (v1.0 semantics §5, allowed 26 Nov 2026)
    | op `elem` ["<", "<=", ">", ">="] -> pure (OpGlobal ("String." ++ op))
    | op == "-" -> pure (OpGlobal "String.-") -- deconcatenation: suffix removal
    | otherwise -> OpPrim op <$ report ("(" ++ op ++ ") is not defined for String")
  TAp (TC "List") _
    | op == "+" -> pure (OpGlobal "List.+")
    | op == "-" -> pure (OpGlobal "List.-") -- deconcatenation: suffix removal
    | otherwise -> OpPrim op <$ report ("(" ++ op ++ ") is not defined for List")
  TV v -> do
    carriers <- carrierReps
    case IM.lookup v carriers of
      Just (Carrier pn sg _)
        | op `elem` maybe [] (map fst) (M.lookup sg sigs) -> pure (OpProj pn op)
        | otherwise ->
            OpPrim op <$ report ("(" ++ op ++ ") used at carrier of sig " ++ sg ++ ", which lacks it")
      Nothing -> do
        -- unconstrained: default to Int (numeric default)
        unify "numeric default" (TV v) tInt
        pure (case op of "%" -> OpGlobal "Int.mod"; "^" -> OpGlobal "Int.pow"; _ -> OpPrim op)
  -- A CONCRETE TYPE CARRIES ITS OWN OPERATORS. `String.+` and `List.+`
  -- above are the two the compiler happens to know by name; every
  -- other type says so in the operator's own signature, so no
  -- instance table and no new syntax is needed -- a global named
  -- `<Anything>.<op>` whose first parameter is this type IS the
  -- implementation, and the specializer sees an ordinary call.
  other
    | Just tn <- headCon other,
      [g] <- namedOpTargets env tn op ->
        pure (OpGlobal g)
    | Just tn <- headCon other,
      gs@(_ : _ : _) <- namedOpTargets env tn op ->
        OpPrim op <$ report (ambiguousOp op tn gs)
  other -> do
    p <- prettyT other
    OpPrim op <$ report ("(" ++ op ++ ") is not defined for " ++ p)

vectorParamFor :: Int -> Type -> I (Maybe LayoutSlot)
vectorParamFor k el = do
  owners <- gets iVecOwners
  plans <- gets iVecPlans
  pure $ do
    n <- IM.lookup k owners
    i <- lookup el (zip (M.findWithDefault [] n plans) [0 ..])
    pure (LayoutSlot n i)

vectorEvidence :: Int -> Type -> I LayoutEvidence
vectorEvidence k el = do
  param <- vectorParamFor k el
  case param of
    Just slot -> pure (ForwardLayout el slot)
    Nothing -> vectorLiteralFor "Vector layout evidence" el >>= pure . maybe (StaticLayout el "") id

vectorSiteLayout :: Int -> Name -> Type -> I OpTarget
vectorSiteLayout k name el = do
  param <- vectorParamFor k el
  case param of
    Just slot -> pure (OpVector (vectorBuilder name) (ForwardLayout el slot))
    Nothing -> vectorLiteralFor name el >>= pure . maybe (OpPrim "") (OpVector (vectorBuilder name))

vectorBuilder :: Name -> VectorBuilder
vectorBuilder "Vector.Lin.new" = BuildEmpty
vectorBuilder "Vector.Lin.fromList" = BuildFromList
vectorBuilder "Vector.Lin.map" = BuildMap
vectorBuilder name = error ("unknown vector layout builder: " ++ name)

vectorLiteralFor :: Name -> Type -> I (Maybe LayoutEvidence)
vectorLiteralFor name el
  | unresolvedLayoutType el = Nothing <$ report (name ++ ": the output element layout is polymorphic; give it a concrete type (use Vector.Lin.mapSame for a representation-preserving generic map)")
  | Just spec <- canonicalLayout el = pure (Just (StaticLayout el spec))
  | otherwise = Nothing <$ report (name ++ ": floats require a scalar or a finite tuple/closed record layout; this element layout is unsupported")

