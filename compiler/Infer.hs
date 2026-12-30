{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE TupleSections #-}

{-# OPTIONS_GHC -Wno-missing-export-lists #-}
{-# LANGUAGE FlexibleContexts #-}

-- Intent: Type inference for both front ends, and what the passes after it need to
-- know of its answer. One run (`sessionRun`, behind `inferTopsChecked`,
-- `inferTopsInterfaces` and the REPL's `inferTopsSession`) infers the definitions in
-- order of dependency, resolves each operator once its types are solved, and answers
-- the program rewritten, with its errors, its schemes, the evidence that typed Core is
-- made from, and the ownership shapes of definitions and of single uses
-- (`sessionRecordLinSigs`, `sessionUses`). It judges types alone: whether a linear
-- value is used once is for Frontend.Linearity to say, from those shapes.
--
-- Infer.hs — Hindley–Milner inference with row-polymorphic records for Sol.
--
-- Submodules:
--   * Infer.Builtins  — built-in primitive/constructor schemes and linearity shapes
--   * Infer.Pretty    — zonking, pretty-printing, canonical type keys, float-field checks
--   * Infer.Unify     — unification, generalization, skolem checks, surface annotation lowering
--   * Infer.Operators — post-solve operator resolution and vector layout evidence

module Infer
  ( module Infer,
    module Type.Syntax,
    module Infer.State,
    module Infer.Result,
    module Infer.Elaboration,
    module Infer.Builtins,
    module Infer.Pretty,
    module Infer.Unify,
    module Infer.Operators,
    module Ownership.TypeShape
  ) where

import qualified Data.Binary as Bin
import Control.DeepSeq (force)
import Control.Monad (foldM, forM, forM_, unless, when)
import Control.Monad.State.Strict
import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.IntSet as IS
import qualified Data.IntMap.Strict as IM
import qualified Data.List
import Data.List (foldl', intercalate, isPrefixOf, nub)
import Data.Char (isAlphaNum)
import qualified Data.Map.Strict as M
import qualified Data.Map.Lazy as Lazy
import qualified Data.Set as S
import Exhaust (checkArms, checkClauses, refutableBinding, siblingsOf)
import Core.Syntax (Name)
import Compiler.VectorLayout
import Compiler.Trap
import Frontend.LinearTypes (declaredLinear, owners)
import Frontend.Paths (bareName)
import Frontend.RecordNames (Endless (..), endlessRecords)
import Frontend.Syntax
import Frontend.Traverse
import Ownership.Shape
import Ownership.TypeShape
import Type.Syntax
import Type.Relation (sameType, fieldType)
import qualified Diagnostic.Syntax as Diag
import Diagnostic.Suggest (closest, didYouMean, near)
import Source.Span (SourceOffset(..))
import Infer.State
import Infer.Result
import Precond (openDivision)
import Infer.Session
import Infer.Elaboration
import Infer.Trace
import Infer.Builtins
import Infer.Pretty
import Infer.Unify
import Infer.Operators
import qualified Infer.Evidence as Evidence
import Core.Identity (Namespace, ExprId)
import Struct (Sigs, Structs)

-- ---- pattern inference ------------------------------------------------------

inferPattern :: TEnv -> SPat -> I (Type,TEnv,PatternInfo)
inferPattern cons p = do
  (t,env,children) <- case p of
    PWild -> do a<-freshT; pure (a,M.empty,[])
    PInt _ -> pure (tInt,M.empty,[])
    PStr _ -> pure (tStr,M.empty,[])
    PVar n -> do a<-freshT; pure (a,M.singleton n (mono a),[])
    PSig n _ -> do a<-freshT; pure (a,M.singleton n (mono a),[])
    PTup ps -> do
      (ts,envs,cs)<-unzip3 <$> mapM (inferPattern cons) ps
      pure (TTupT ts,M.unions envs,cs)
    PRec ns -> do
      fs<-mapM (\n -> (,) n <$> freshT) ns
      tail'<-freshR
      pure (TRec (foldr (\(n,t) r -> RExt n t r) tail' fs),M.fromList [(n,mono t) | (n,t)<-fs],[])
    PCon c ps -> do
      (ts,envs,cs)<-unzip3 <$> mapM (inferPattern cons) ps
      res<-freshT
      case M.lookup c cons of
        -- the same question an unbound name in an expression asks, over the
        -- constructors alone: a pattern can name nothing else
        Nothing -> report ("I can't find a constructor `" ++ visibleName c ++ "` for this pattern." ++
          maybe " Check the spelling and imports." (\x -> didYouMean (Just x)) (suggestName c (M.keysSet cons)))
        Just sc -> do ct<-instantiate sc; unify ("pattern "++c) ct (foldr TFn res ts)
      pure (res,M.unions envs,cs)
  pure (t,env,PatternInfo p t children M.empty)

rememberPattern :: PatternSite -> PatternInfo -> I ()
rememberPattern site pat = do
  capture<-gets iEvidenceBuilder
  case capture of
    Nothing -> pure ()
    Just _ -> modify (\st -> st {iPatterns=M.insert site pat (iPatterns st)})

rememberExprPattern :: (ExprId -> PatternSite) -> PatternInfo -> I ()
rememberExprPattern site pat = do
  uid<-gets (\st -> iEvidenceBuilder st >>= Evidence.currentExpression)
  forM_ uid (\i -> rememberPattern (site i) pat)

-- constructor -> (its type's name, arity), read off the constructor
-- schemes: the result type after the argument arrows names the type
conTable :: TEnv -> [(Name, (Name, Int))]
conTable cons =
  [ (c, (ty, arity))
    | (c, Forall _ _ t) <- M.toList cons,
      Just (ty, arity) <- [result 0 t]
  ]
  where
    result n = \case
      TFn _ r -> result (n + 1 :: Int) r
      t -> (,n) <$> headCon t

-- ---- expression inference ---------------------------------------------------


-- ---- operator resolution sites ----------------------------------------------
--
-- Arith operators (+ - * /) are ROW-DISPATCHED: inference gives each site
-- a type; after solving, each site rewrites by its operand type —
--   Int         -> the primitive opcode (SBin stays)
--   String      -> String.+            List a -> List.+
--   sig carrier -> s.(+)            (the specializer then monomorphizes)
--   unconstrained -> DEFAULTS to Int (Julia-style numeric default)
-- Inference marks each site (SBin "op#N#+") and resolveSites rewrites.


-- the operators numeric defaulting pins to Int when still at a bare variable
defaultedOps :: [Name]
defaultedOps = ["+", "-", "*", "/", "<", "<=", ">", ">=", "neg"]

newSite :: Name -> Type -> I Int
newSite op t = do
  st <- get
  let n = iNextSite st
  let origins = case iEvidenceBuilder st >>= Evidence.currentExpression of
        Just uid -> IM.insert n uid (iSiteExpressions st)
        Nothing -> iSiteExpressions st
  put st {iNextSite = n + 1, iSites = IM.insert n (op, t) (iSites st),
          iPendingNumeric = if op `elem` defaultedOps then IS.insert n (iPendingNumeric st) else iPendingNumeric st,
          iSiteMarks = IM.insert n (iHere st) (iSiteMarks st),
          iSiteOwners = IM.insert n (iCurrentOwner st) (iSiteOwners st), iSiteExpressions=origins}
  pure n

-- Keep only the local dictionary types that are in scope at an operator.
-- This preserves lexical evidence without retaining the whole inference context.
newOperatorSite :: ICtx -> Name -> Type -> I Int
newOperatorSite ctx op t = do
  k<-newSite op t
  carriers<-gets iCarriers
  let names=S.fromList (map carrierParameter (IM.elems carriers)) `S.intersection` icBound ctx
      scope=M.mapMaybe (\case Forall [] [] ty->Just ty; _->Nothing) (M.restrictKeys (icEnv ctx) names)
  modify (\st -> st {iOperatorScopes=IM.insert k (OperatorScope (icOwner ctx) scope) (iOperatorScopes st)})
  pure k

-- Dictionary member types must be constrained BEFORE generalization. Otherwise
-- an unannotated (+) field is generalized independently of its operands even
-- though resolution later emits a two-argument call through that field.
constrainCarrierSites :: Sigs -> Int -> I ()
constrainCarrierSites sigs first = stabilize
  where
    stabilize = do
      before<-gets (IM.size . iCarrierChoices)
      sites<-gets iSites
      forM_ [(k,op,t) | (k,(op,t))<-IM.toList (snd (IM.split (first-1) sites)),op `elem` ["+","-","*","/","%","^","<","<=",">",">=","neg"]] $ \(k,op,t0)->do
        chosen<-gets (IM.member k . iCarrierChoices)
        unless chosen $ do
          t<-zonk t0
          case t of
            TV _ -> do
              scope<-gets (IM.lookup k . iOperatorScopes)
              candidates<-gets (IM.toList . iCarriers)
              found<-fmap concat $ forM candidates $ \(v,c)->do
                rep<-zonk (TV v)
                case scope of
                  Just (OperatorScope _ locals) | sameType rep t,Just actual<-M.lookup (carrierParameter c) locals -> do
                    a<-zonk actual; r<-zonk (carrierRecord c)
                    pure [c | sameType a r,op `elem` maybe [] (map fst) (M.lookup (carrierSignature c) sigs)]
                  _->pure []
              case reverse found of
                c:_ -> do
                  record<-zonk (carrierRecord c)
                  old<-gets iHere
                  marks<-gets iSiteMarks
                  modify (\st -> st {iHere=IM.findWithDefault Nothing k marks})
                  nerrors<-gets (length . iErrs)
                  case fieldType record [op] of
                    Just member->unify ("("++op++") member of sig "++carrierSignature c) member
                      (if op == "neg" then TFn t t else TFn t (TFn t (if op `elem` ["<","<=",">",">="] then tBool else t)))
                    Nothing->report ("("++op++") missing from its checked signature record")
                  modify (\st ->
                    let (previous,new)=splitAt nerrors (iErrs st)
                        owner=case scope of Just (OperatorScope n _)->n; _->Nothing
                        prefixed=case owner of Just n->map (Diag.inDefinition n) new; _->new
                    in st {iHere=old,iErrs=previous++prefixed,iCarrierChoices=IM.insert k c (iCarrierChoices st)})
                _->pure ()
            _->pure ()
      after<-gets (IM.size . iCarrierChoices)
      when (after>before) stabilize

-- carrier var of an in-scope `(s : Sig)` param: var id -> (param, sig)
addCarrier :: Int -> Carrier -> I ()
addCarrier v sn = modify (\st -> st {iCarriers = IM.insert v sn (iCarriers st)})



-- the Mat4/Vec4 shapes, by their (structural) field sets: records are
-- rows here, so the operator convention is field-name-directed
vec4Fields, mat4Fields :: [Name]
vec4Fields = ["w", "x", "y", "z"]
mat4Fields = ["m" ++ show r ++ show c | r <- [0 :: Int .. 3], c <- [0 :: Int .. 3]]

sortNames :: [Name] -> [Name]
sortNames = Data.List.sort

isInt :: Type -> Bool
isInt (TC "Int") = True
isInt _ = False

recFields :: Type -> Maybe [Name]
recFields (TRec r) = go r
  where
    go RNil = Just []
    go (RExt n _ rest) = (n :) <$> go rest
    go (RV _) = Nothing
recFields _ = Nothing

-- Keep lexical provenance across local aliases. Follow it only for values
-- that can carry a closure, after solving the captured types.
captures :: ICtx -> SExpr -> [Capture]
captures c x =
  [Capture n t (M.findWithDefault [] n (icCaptures c))
  | n <- nub (escaping x), S.member n (icBound c), Just (Forall _ _ t) <- [M.lookup n (icEnv c)]]

  where
    -- A strict application stores its evaluated arguments. In particular,
    -- worker (T.address parent) receives only the address. Never descend
    -- through a lambda this way: its body runs in the other actor.
    escaping e = case unmark e of
      SApp f _ | SVar n <- unmark f,
                 Just (Forall _ _ (TFn _ (TAp (TC "Actor") _))) <- M.lookup n (icEnv c) -> []
      SApp f a -> escaping f ++ escaping a
      _ -> sFree e

transfer :: ICtx -> SExpr -> SExpr -> Type -> Type -> I ()
transfer ctx f x tf tx = do
  -- Inspect the instantiated signature so aliases of spawn work too.
  let record = modify (\st -> st {iTransfers=(iCurrentOwner st,iHere st,tx,captures ctx x):iTransfers st})
  case unmark f of
    SApp g _ | SVar n <- unmark g, Just (Forall _ _ (TFn (TAp (TC "Actor") q) (TFn msg _))) <- M.lookup n (icEnv ctx), q == msg -> record
    _ -> do
      -- Curried calls (spawnOn, spawnCap) have a solved result variable.
      let chase (TV v) = do
            sub <- gets iSub
            maybe (pure (TV v)) chase (IM.lookup v sub)
          chase t = pure t
      signature <- chase tf
      case signature of
        TFn (TFn (TAp (TC "Self") _) _) (TAp (TC "Actor") _) -> record
        TFn (TFn (TAp (TC "Self") _) _) (TAp (TAp (TC "Result") (TAp (TC "Actor") _)) _) -> record
        TFn (TFn (TAp (TC "Self") _) _) _ | SApp g _ <- unmark f, SVar n <- unmark g,
          takeWhile (/='@') n == "aside" -> record
        _ -> pure ()

inferE :: ICtx -> SExpr -> I (Type, SExpr)
inferE ctx e0 = do
  previous<-gets iCurrentOwner
  modify (\s -> s {iCurrentOwner=icOwner ctx})
  result<-withExprEvidence ctx e0 (inferERaw ctx e0)
  modify (\s -> s {iCurrentOwner=previous})
  pure result

-- `toString` is a reserved name (render resolution, Q9 and section 12 of
-- docs/2026-12-15-RENDER-RESOLUTION-INTENT.md). A later version looks in
-- scope for a `toString : T -> String` when a T is put into a string, so a
-- program that already has such a function for another purpose would print
-- something else then. Reserving the name after the freeze would break that
-- program; a warning before it does not. Today the function is an ordinary
-- one and nothing calls it for the program. Only a function of one argument
-- to String could ever be chosen, so only that is warned about, at the top
-- level or inside a body, wherever it is defined.
reserveToString :: Name -> Type -> I ()
reserveToString n t0
  | takeWhile (/= '@') n /= "toString" = pure ()
  | otherwise = do
      t <- zonk t0
      case t of
        TFn a r | r == tStr -> do
          shown <- prettyAsWritten (TFn a r)
          warnCode Diag.ReservedName
            ( "toString is a reserved name. A later version will call a toString in scope when a value is put into a string (\"{x}\", str, print), and this one has the type for it: "
                ++ shown
                ++ ". Nothing calls it for you today. If it is not that rendering, give it another name"
            )
        _ -> pure ()

-- The type of a lambda or a local function, for the linearity checker
-- (sessionUses), which finds it by the mark on the body. A path literal, a
-- handler or a rewrite makes several functions under one mark, with the same
-- parameters: the body of a later one wears that mark once more.
rememberFunction :: [Name] -> SExpr -> Type -> I SExpr
rememberFunction ps body t = do
  st <- get
  let key b = (iCurrentOwner st, functionKey (iHere st) ps b)
      free b = key b `M.notMember` iFunctions st
      told b = case key b of
        (_, (Just (SourceOffset o), _, _)) | not (free b) -> told (SMark o b)
        _ -> b
      body' = told body
  put st {iFunctions = M.insertWith (++) (key body') [t] (iFunctions st)}
  pure body'

-- the type of a use of a constructor or a generic local function, for the same
rememberUse :: Name -> Scheme -> Type -> I ()
rememberUse n sc t = case sc of
  Forall [] _ _ -> pure ()
  _ -> modify (\st -> st {iUses = M.insertWith (++) n [(iCurrentOwner st, t, iHere st)] (iUses st)})

inferERaw :: ICtx -> SExpr -> I (Type, SExpr)
inferERaw ctx e0 = case e0 of
  -- position wrapper: remember the statement we are inside (errors
  -- reported below it carry its offset), infer through, keep the mark
  SMark o e -> do
    old <- gets iHere
    modify (\s -> s {iHere = Just (SourceOffset o)})
    (t, e') <- inferE ctx e
    modify (\s -> s {iHere = old})
    pure (t, SMark o e')
  -- a division whose divisor is not proved nonzero: whether it can trap
  -- depends on what it divides, known once its site is resolved
  -- (Infer.Result.inferenceDivisions). The mark goes no further
  SApp (SVar mark) division@(SBin _ _ _) | mark == openDivision -> do
    (t, division') <- inferE ctx division
    case division' of
      SBin op _ _ | Just rest <- Data.List.stripPrefix markerPrefix op ->
        modify (\s -> s {iDivisions = IS.insert (read (takeWhile (/= '#') rest)) (iDivisions s)})
      _ -> pure ()
    pure (t, division')
  -- @paths (parsed by the shared grammar as (Path "…")) are URL strings
  -- in the HostedBytecode profile; the AOT tiers expand them
  -- structurally before inference (expandPathLits) and never reach here
  SApp (SVar "Path") (SStrI [SegStr _]) | ipPathStr (icProf ctx) -> pure (tStr, e0)
  -- ?name / ?? — typed holes (parsed as this shape).  A fresh var lets
  -- everything AROUND the hole typecheck.  Named holes are recorded and
  -- REFUSE compilation later (with the zonked type); ?? elaborates to a
  -- runtime trap so the pipeline before it still runs.
  SApp (SVar "?hole") (SStrI [SegStr hn]) -> do
    a <- freshT
    modify (\st -> st {iHoles = iHoles st ++ [(hn, a)]})
    if null hn
      then do
        k <- gets (length . iHoles)
        pure (a, SApp (SVar "?trap!") (SInt (fromIntegral k - 1)))
      else pure (a, e0)
  SApp (SVar "Vector.Lin.newAs") (SStrI [SegStr spec]) | ipVectorLayouts (icProf ctx) -> do
    ts <- mapM (\c -> case c of
      'i' -> pure tInt
      'd' -> pure tF64
      's' -> pure tF32
      'b' -> freshT
      _ -> freshT <* report "Vector.Lin.newAs: layout chars must be i, d, s, or b") spec
    when (null spec) (report "Vector.Lin.newAs: layout must name at least one column")
    let el = case ts of [t] -> t; _ -> TTupT ts
    site <- newSite ("vec-declared:" ++ spec) el
    pure (tVector el, SApp (SVar (markerPrefix ++ show site ++ "#vec")) e0)
  SInt n -> pure (tInt, SInt n)
  SStrI segs -> do
    segs' <- forM segs $ \case
      SegExpr e -> do
        -- interpolation str's anything -- so each segment is a str!
        -- site: floats rewrite to their render prims, structures
        -- containing floats are refused, everything else passes
        -- through untouched (the marker strips to the bare segment).
        (te, e') <- inferE ctx e
        site <- newSite "str!" te
        pure (SegExpr (SApp (SVar (markerPrefix ++ show site ++ "#str!")) e'))
      o -> pure o
    pure (tStr, SStrI segs')
  -- the keyed-list fold (Frontend/KeyedListFold.hs): the fold as written and
  -- the fold rewritten onto a table are both typed, the rewritten one as a
  -- function of a MapLin keyed by the list's key; the site picks the table's
  -- kind once the key type is solved (Int, String), or the fold as written
  SApp (SApp (SVar "fprKeyedFold#") orig) fast -> do
    (to, o') <- inferE ctx orig
    (tf, f') <- inferE ctx fast
    k <- freshT
    v <- freshT
    unify "keyed-list fold" tf (TFn (tMapLin k v) to)
    site <- newSite "keyedfold!" k
    pure (to, SApp (SApp (SVar (markerPrefix ++ show site ++ "#keyedfold")) o') f')
  SApp (SVar h) arg | h `elem` ["str", "print"] -> do
    -- same guard as interpolation: str/print of a bare float routes
    -- through F64.str/F32.str (str of the resulting String is the
    -- identity; print of it prints the bytes), a float-containing
    -- structure is refused, anything else is untouched.
    -- the head of an application is not a value: drop the strvalue! site
    -- the SVar case below makes for it, the str! site here guards the call
    firstHeadSite <- gets iNextSite
    (tf, _) <- inferE ctx (SVar h)
    modify (\st -> st {iSites = IM.filterWithKey (\k (op, _) -> k < firstHeadSite || op /= "strvalue!") (iSites st)})
    (ta, a') <- inferE ctx arg
    r <- freshT
    unify h tf (TFn ta r)
    site <- newSite "str!" ta
    pure (r, SApp (SVar h) (SApp (SVar (markerPrefix ++ show site ++ "#str!")) a'))
  -- `str` or `print` passed as a value (`List.map str xs`) has no argument
  -- for the str! guard above to rewrite, so `List.map str [1.5]` handed raw
  -- float bits to the tid-directed render and crashed. A strvalue! site on
  -- the argument type refuses a float there, and a type variable carries the
  -- requirement to the callers as (==)'s does. Eta-expanding here instead
  -- would let a bare float through F64.str, but the typed desugaring
  -- (planExpr) has no plan for a generated wrapper around a reference.
  SVar h | h `elem` ["str", "print"], not (S.member h (icBound ctx)), Just sc <- M.lookup h (icEnv ctx) -> do
    tf <- instantiate sc
    ta <- freshT
    r <- freshT
    unify h tf (TFn ta r)
    _ <- newSite "strvalue!" ta
    rememberUse h sc tf
    pure (tf, SVar h)
  SVar n -> do
    (t, e') <-
      case M.lookup n (icEnv ctx) of
        Just sc -> do
          t <- instantiate sc
          -- remembered for the polymorphic-equality check (checkEqInstances)
          case sc of
            Forall (_ : _) _ _ | not (S.member n (icBound ctx)) -> do
              owner <- gets iCurrentOwner
              here <- gets iHere
              modify (\st -> st {iEqInstances = M.insertWith (++) n [(owner, t, here)] (iEqInstances st)})
            _ -> when (S.member n (icBound ctx)) (rememberUse (M.findWithDefault n n (icEvidence ctx)) sc t)
          pure (t, SVar n)
        Nothing -> case M.lookup n (icCons ctx) of
          Just sc -> do
            t <- instantiate sc
            rememberUse n sc t
            pure (t, SVar n)
          Nothing -> do
            tops <- gets iTopNames
            let removed = lookup n removedBuiltins
                -- a member that left its std module says what to write instead;
                -- the hash stays on the names so the error writes them as the
                -- program names that module (Diagnostic.Syntax.asWritten)
                twin = removedTwin (\m -> M.member m (icEnv ctx)) n
                guess = case (removed, twin) of
                  (Nothing, Nothing) -> suggestName n (S.unions [M.keysSet (icEnv ctx), M.keysSet (icCons ctx), tops])
                  _ -> Nothing
                shown = visibleName n
                message = case (removed, twin) of
                  (Just why, _) -> "unbound name: " ++ shown ++ " (" ++ why ++ ")"
                  (Nothing, Just why) -> "unbound name: " ++ n ++ " (" ++ why ++ ")"
                  (Nothing, Nothing) -> "I can't find '" ++ shown ++ "' in scope." ++
                    maybe " Check the spelling and imports." (\x -> " Did you mean '" ++ x ++ "'?") guess
            reportFact Diag.UnboundName (Just (Diag.UnknownName shown guess)) message
            (,SVar n) <$> freshT
    -- constructor with a ?? field: the VALUE types normally; CALLING it
    -- traps at runtime (eta-wrapped, so earlier args still evaluate)
    hc <- gets iHoledCons
    case [ar | (c, ar) <- S.toList hc, c == n] of
      (ar : _) ->
        pure (t, foldr (\i b -> SLam ["?c" ++ show (i :: Int)] b) (SApp (SVar "error") (SStrI [SegStr (trapMessage (ConstructorHole n))])) [1 .. ar])
      [] | n `elem` ["Enum.toInt", "Enum.ofInt", "Enum.all", "Enum.count", "Enum.succ", "Enum.pred"] -> do
             site <- newSite ("enum-value:" ++ n) t
             pure (t, SApp (SVar (markerPrefix ++ show site ++ "#enum")) e')
         | ipVectorLayouts (icProf ctx) && n == "Vector.Lin.newAs" ->
             (t, e') <$ report "Vector.Lin.newAs requires a literal layout; dynamic or aliased layout declarations are not type-safe"
         | ipVectorLayouts (icProf ctx) && n `elem` ["Vector.Lin.new", "Vector.Lin.fromList", "Vector.Lin.map"] -> do
             site <- newSite ("vec-value:" ++ n) t
             pure (t, SApp (SVar (markerPrefix ++ show site ++ "#vec")) e')
         | n == "Vector.Lin.mapSame" -> pure (t, SVar "Vector.Lin.map")
         | ipVectorLayouts (icProf ctx), Just key <- M.lookup n (icEvidence ctx) -> do
             site <- newSite ("vec-reference:" ++ key) t
             pure (t, SApp (SVar (markerPrefix ++ show site ++ "#vec")) (SVar key))
         | ipVectorLayouts (icProf ctx), not (S.member n (icBound ctx)) -> do
             site <- newSite ("vec-reference:" ++ n) t
             pure (t, SApp (SVar (markerPrefix ++ show site ++ "#vec")) e')
         | otherwise -> pure (t, e')
  SApp f x -> do
    -- Count the whole call's arguments on the way down, so that a callee that
    -- turns out to take fewer can say how many the call gives.
    let outside = icArgsOutside ctx
        inner = case f of SApp{} -> outside + 1; _ -> 0
        spine = \case SApp g _ -> 1 + spine g; _ -> 0 :: Int
        -- The name keeps its module hash: the renderer turns it into the name as written.
        callee = \case SApp g _ -> callee g; SVar n -> Just n; _ -> Nothing
        given = spine f + 1
    (tf, f') <- inferE ctx {icArgsOutside = inner} f
    (tx, x') <- inferE ctx {icArgsOutside = 0} x
    r <- freshT
    let self = case (f, x) of (SVar a, SVar b) -> a == b; _ -> False
    unifyApplication (Call (describe f) (callee f) given (given + outside) self) tf tx r
    transfer ctx f x tf tx
    pure (r, SApp f' x')
  SLam ps b -> do
    pvs <- mapM (const freshT) ps
    let env' = M.fromList (zip ps (map mono pvs))
    bodyCtx <- extendScoped Evidence.LambdaParameter env' ctx
    (tb, b') <- inferE bodyCtx b
    let t = foldr TFn tb pvs
    (t,) . SLam ps <$> rememberFunction ps b' t
  SBlock stmts fin -> do
    (stmts', fin', t) <- goBlock ctx 0 stmts
    pure (t, SBlock stmts' fin')
    where
      goBlock c _ [] = do (t, fin') <- inferE c fin; pure ([], fin', t)
      goBlock c index (SBind n ps rhs : rest) = do
        a <- freshT
        startSite <- gets iNextSite
        let generic = ipVectorLayouts (icProf c) && (not (null ps) || isLamE rhs)
            key = if generic then "$localVector." ++ n ++ "." ++ show startSite else n
            localCtx cx = if generic then cx {icEvidence=M.insert n key (icEvidence cx)} else cx
        cRec0 <- extendScoped Evidence.LocalBinding (M.singleton n (mono a)) c
        let cRec = localCtx cRec0
        pvs <- mapM (const freshT) ps
        let env' = M.fromList (zip ps (map mono pvs))
        -- A strict rebinding reads the previous value, as in m = insert k v m.
        -- Function definitions bind their own name for recursive calls.
        let rhsScope | not (bindsFunction ps rhs) && M.member n (icEnv c) = c
                     | otherwise = cRec
        rhsCtx <- extendScoped Evidence.ClauseParameter env' rhsScope
        (tb, rhs0) <- inferE rhsCtx rhs
        let t = foldr TFn tb pvs
        rhs' <- if null ps then pure rhs0 else rememberFunction ps rhs0 t
        unify ("local " ++ n) a t
        reserveToString n t
        sc <-
          if null ps && not (isLamE rhs)
            then pure (mono t)
            else generalize (icEnv c) t
        when generic $ do
          endSite <- gets iNextSite
          tz <- zonk t
          modify (\st -> st {iDefTypes=M.insert key tz (iDefTypes st),
            iLocalLayoutSchemes=M.insert key sc (iLocalLayoutSchemes st),
            iLocalLayoutBindings=maybe (iLocalLayoutBindings st) (\uid->M.insert key uid (iLocalLayoutBindings st)) (M.lookup n (icLocalIds cRec0)),
            iVecOwners=IM.union (iVecOwners st) (IM.fromList [(i,key) | i <- [startSite..endSite-1]])})
        restCtx <- refineScoped n sc cRec
        rememberExprPattern (`LocalOf` index)
          (PatternInfo (PVar n) t [PatternInfo (PVar v) ty [] (icLocalIds rhsCtx) | (v,ty)<-zip ps pvs] (icLocalIds cRec0))
        forM_ (M.lookup n (icLocalIds cRec0)) $ \uid ->
          modify (\st -> st {iBinderTargets=M.insert uid key (iBinderTargets st)})
        let deps = captures rhsScope (if null ps then rhs else SLam ps rhs)
            next = restCtx {icCaptures=Lazy.insert n deps (icCaptures restCtx)}
        (rest', fin', tr) <- goBlock (localCtx next) (index+1) rest
        pure (SBind key ps rhs' : rest', fin', tr)
      goBlock c index (SBindPat p rhs : rest) = do
        (tr, rhs') <- inferE c rhs
        (tp, benv, pat) <- inferPattern (icCons c) p
        unify "let pattern" tp tr
        -- a refutable pattern would trap at run time when it misses, so it
        -- is an error from 1.0 (v1.0 goal amendment §1.9; a warning in 0.18)
        forM_ (refutableBinding (siblingsOf (conTable (icCons c))) p) $ \(shown, missed) ->
          reportCode Diag.CoverageError
            ("refutable pattern in a binding: " ++ shown ++ " -- it does not match " ++ missed
              ++ "; write a case with an arm for it: case ... of " ++ shown ++ " -> ... | " ++ missed ++ " -> ...")
        restCtx <- extendScoped Evidence.PatternBinding benv c
        rememberExprPattern (`BindingOf` index) (bindPattern (icLocalIds restCtx) pat)
        let deps = captures c rhs
            next = restCtx {icCaptures=Lazy.union (Lazy.map (const deps) benv) (icCaptures restCtx)}
        (rest', fin', tfin) <- goBlock next (index+1) rest
        pure (SBindPat p rhs' : rest', fin', tfin)
      goBlock c index (SUnit rhs : rest) = do
        (tr, rhs') <- inferE c rhs
        unify "statement" (TC "Unit") tr
        (rest', fin', tfin) <- goBlock c (index+1) rest
        pure (SUnit rhs' : rest', fin', tfin)
      isLamE SLam {} = True
      isLamE _ = False
  SCase scrut arms -> do
    (ts, scrut') <- inferE ctx scrut
    res <- freshT
    arms' <- forM (zip [0..] arms) $ \(index,(p,e)) -> do
      (tp, benv, pat) <- inferPattern (icCons ctx) p
      unify "case scrutinee" tp ts
      armCtx <- extendScoped Evidence.PatternBinding benv ctx
      rememberExprPattern (`ArmOf` index) (bindPattern (icLocalIds armCtx) pat)
      (te, e') <- inferE armCtx e
      unify "case arm" te res
      pure (p, e')
    -- coverage (Exhaust): unreachable arms and non-exhaustive cases
    -- are errors; the constructor sets come from the same environment
    -- the patterns were typed against
    let guarded = case unmark scrut of SVar v -> guardedCase `isPrefixOf` v; _ -> False
    mapM_ report (checkArms (siblingsOf (conTable (icCons ctx))) guarded [(p, isCoveredArm e) | (p, e) <- arms])
    pure (res, SCase scrut' arms')
  SBin op a b -> inferBin ctx op a b
  SUnary op a -> do
    (ta, a') <- inferE ctx a
    site <- newOperatorSite ctx (if op == "-" then "neg" else op) ta
    pure (ta, SUnary (markerPrefix ++ show site ++ "#" ++ op) a')
  SProj e path -> do
    (te, e') <- inferE ctx e
    t <- foldM projOne te path
    pure (t, SProj e' path)
    where
      projOne t f = do
        a <- freshT
        rest <- freshR
        unify ("projection ." ++ f) t (TRec (RExt f a rest))
        pure a
  SRec fs -> do
    tfs <- forM fs $ \(n, e) -> do (t, e') <- inferE ctx e; pure (n, t, e')
    pure
      ( TRec (foldr (\(n, t, _) r -> RExt n t r) RNil tfs),
        SRec [(n, e') | (n, _, e') <- tfs]
      )
  SUpd m as -> do
    (tm, m') <- inferE ctx m
    as' <- forM as $ \(path, e) -> do
      (te, e') <- inferE ctx e
      constrainPath tm path te
      pure (path, e')
    pure (tm, SUpd m' as')
    where
      constrainPath t [] te = unify "record update" t te
      constrainPath t (f : rest) te = do
        a <- freshT
        tl <- freshR
        unify ("update ." ++ f) t (TRec (RExt f a tl))
        constrainPath a rest te
  STup es -> do
    tes <- mapM (inferE ctx) es
    pure (TTupT (map fst tes), STup (map snd tes))
  SList es -> do
    a <- freshT
    es' <- forM es $ \e -> do
      (t, e') <- inferE ctx e
      unify "list element" a t
      pure e'
    pure (tList a, SList es')
  SDelay e -> do
    (t, e') <- inferE ctx e
    pure (tcon "Inf" [t], SDelay e')
  SForce e -> do
    (te, e') <- inferE ctx e
    a <- freshT
    unify "force" te (tcon "Inf" [a])
    pure (a, SForce e')

-- Offer one unambiguous spelling correction, within the same namespace.
-- Exclude generated names and avoid guessing at short variable names.
-- A module member is renamed to `name@hash`: compare it only with the
-- members of that same module, and answer with the name as written.
suggestName :: Name -> S.Set Name -> Maybe Name
suggestName name scope
  | length leaf >= 3, [candidate] <- take 2 (nub matches) = Just candidate
  | otherwise = Nothing
  where
    split = break (== '.') . reverse
    (base,tag) = break (== '@') name
    (leaf,prefix) = split base
    matches = [visibleName n | n <- concatMap written (S.toList scope), n /= name,
                   let (b,t) = break (== '@') n, t == tag,
                   all (\c -> isAlphaNum c || c `elem` "_.'") b,
                   let (other,ns) = split b, ns == prefix, near leaf other]
    -- a parameter that the clauses of a local function name differently (`a|x`)
    written n = case break (== '|') n of
      (a,'|':rest) -> a : written rest
      _ -> [n]

-- The name as the programmer wrote it, without a module's hash.
visibleName :: Name -> Name
visibleName = takeWhile (/= '@')

describe :: SExpr -> String
describe = \case
  SVar n -> "application of " ++ visibleName n
  SApp f _ -> describe f
  _ -> "application"

inferBin :: ICtx -> Name -> SExpr -> SExpr -> I (Type, SExpr)
inferBin ctx op a b = case op of
  "|>" -> do
    (ta, a') <- inferE ctx a
    (tb, b') <- inferE ctx b
    r <- freshT
    unify "(|>)" tb (TFn ta r)
    pure (r, SBin op a' b')
  ">>" -> do
    (_, a') <- inferE ctx a
    (tb, b') <- inferE ctx b
    pure (tb, SBin op a' b')
  "::" -> do
    (ta, a') <- inferE ctx a
    (tb, b') <- inferE ctx b
    unify "(::)" tb (tList ta)
    pure (tb, SBin op a' b')
  "|>?" -> do
    (ta, a') <- inferE ctx a
    (tb, b') <- inferE ctx b
    x <- freshT; y <- freshT; err <- freshT
    unify "(|>?) source" ta (tcon "Result" [x, err])
    unify "(|>?) fn" tb (TFn x (tcon "Result" [y, err]))
    pure (tcon "Result" [y, err], SBin op a' b')
  _ | op `elem` ["and", "or"] -> do
        (ta, a') <- inferE ctx a
        (tb, b') <- inferE ctx b
        unify ("(" ++ op ++ ") left") ta tBool
        unify ("(" ++ op ++ ") right") tb tBool
        pure (tBool, SBin op a' b')
  _ | op `elem` ["+", "-", "*", "/", "%", "^"] -> do
        (ta, a') <- inferE ctx a
        (tb, b') <- inferE ctx b
        -- MATRIX * VECTOR: `*` on the Mat4/Vec4 shapes elaborates to
        -- the library multiply, so `mvp * vert` is real syntax and the
        -- Vector.map specializer sees an ordinary known call it can lower
        -- to fused multiply-add column loops (the axpb shape).
        za <- zonk ta
        zb <- zonk tb
        let m4 = ipMat4 (icProf ctx) -- only where the prelude has mulMM/mulMV
            isShape ns t = maybe False ((== ns) . sortNames) (recFields t)
            matL = m4 && isShape mat4Fields za
            matR = m4 && isShape mat4Fields zb
            vecR = m4 && isShape vec4Fields zb
        case op of
          "*" | matL && matR -> do
                (tr, _) <- inferE ctx (SApp (SApp (SVar "mulMM") a) b)
                pure (tr, SApp (SApp (SVar "mulMM") a') b')
              -- fire when EITHER side pins the shape: H-M order means a
              -- lambda param's type may still be open on one side
              | matL || (vecR && not (isInt za)) -> do
                (tr, _) <- inferE ctx (SApp (SApp (SVar "mulMV") a) b)
                pure (tr, SApp (SApp (SVar "mulMV") a') b')
          _ -> do
            t <- freshT
            -- MIXED OPERAND TYPES: when both sides are already concrete and
            -- at least one is a user type (Vector, Matrix, ...), the operator
            -- may be a two-typed global (`Matrix * Vector`, `Int * Vector`),
            -- so unification with the site type is deferred to resolution;
            -- every other site unifies eagerly exactly as before
            let builtinTy c = c `elem` ["Int", "I32", "I64", "F64", "F32", "String", "List", "Bool", "Unit"]
                userTy ty = maybe False (not . builtinTy) (headCon ty)
                concreteTy ty = headCon ty /= Nothing
            site <- newOperatorSite ctx op t
            if concreteTy za && concreteTy zb && (userTy za || userTy zb)
              then modify (\st -> st {iPairs = IM.insert site (ta, tb) (iPairs st)})
              else do
                unify ("(" ++ op ++ ")") ta t
                unify ("(" ++ op ++ ")") tb t
            pure (t, SBin (markerPrefix ++ show site ++ "#" ++ op) a' b')
    | op `elem` ["<", "<=", ">", ">="] -> do
        (ta, a') <- inferE ctx a
        (tb, b') <- inferE ctx b
        -- ordered comparison is a SITE like arith: Int (the numeric
        -- default) or a float width, decided post-solve
        t <- freshT
        unify ("(" ++ op ++ ")") ta t
        unify ("(" ++ op ++ ")") tb t
        site <- newOperatorSite ctx op t
        pure (tBool, SBin (markerPrefix ++ show site ++ "#" ++ op) a' b')
    | op `elem` ["==", "!="] -> do
        (ta, a') <- inferE ctx a
        (tb, b') <- inferE ctx b
        unify ("(" ++ op ++ ")") ta tb
        -- floats rewrite to IEEE compare prims (NaN /= NaN); everything
        -- else keeps the generic shallow veq, exactly as before
        site <- newOperatorSite ctx op ta
        pure (tBool, SBin (markerPrefix ++ show site ++ "#" ++ op) a' b')
    | otherwise -> do
        -- user-defined operator: an ordinary binding applied infix
        (t, _) <- inferE ctx (SVar op)
        (ta, a') <- inferE ctx a
        (tb, b') <- inferE ctx b
        r <- freshT
        unify ("(" ++ op ++ ")") t (TFn ta (TFn tb r))
        pure (r, SBin op a' b')


inferTopsInterfaces :: IProf -> Sigs -> Structs -> [STop] -> ([String], [(Name, String)], [(String, String)], [(Name, ([LShape], LShape))], [STop], [(Name, Type)])
inferTopsInterfaces prof sigs structs tops =
  let r = inferTopsResult Nothing prof sigs structs tops
  in (inferenceErrors r, inferenceNotes r, inferenceHoles r,
      inferenceLinearity r, inferenceTops r, inferenceInterfaces r)

inferTopsChecked :: Namespace -> IProf -> Sigs -> Structs -> [STop] -> InferenceResult
inferTopsChecked ns = inferTopsResult (Just ns)

inferTopsResult :: Maybe Namespace -> IProf -> Sigs -> Structs -> [STop] -> InferenceResult
inferTopsResult capture prof sigs structs tops =
  let (r,_,_) = inferTopsSession False Nothing capture prof sigs structs tops in r

-- The Sol REPL may reuse closed schemes and fully resolved clauses when the
-- declaration context and old clauses are unchanged; fresh non-shadowing
-- bindings may be appended. Evals are always inferred again.
-- Evidence-producing/native profiles never use this session boundary.
inferTopsSession :: Bool -> Maybe CheckedDefinitions -> Maybe Namespace -> IProf -> Sigs -> Structs -> [STop]
                 -> (InferenceResult, Maybe CheckedDefinitions, Int)
inferTopsSession session previous capture prof sigs structs tops =
  let eligible = session && not (ipVectorLayouts prof) && case capture of Nothing -> True; _ -> False
      contextKey = Bin.encode (sigs, structs, show (ipBuiltins prof), ipTopEvals prof, ipPathStr prof, ipMat4 prof)
      reused = if eligible then matchingDefinitions contextKey tops previous else Nothing
      seeds = maybe M.empty checkedSchemes reused
      oldBinds = [(n, ps, g, b) | t <- maybe [] checkedTops reused, TBind n ps g b <- [t]]
      endless = endlessRecords tops
      aliases = M.fromList [(n, fs) | TShape n fs <- tops] `M.withoutKeys` S.fromList (map endlessName endless)
      -- every bind's clauses in source order, indexed once per run (inferSCC
      -- and the dependency graph used to rescan all of `tops` per name)
      clauseMap = M.fromListWith (flip (++)) [(n, [(ps, g, b)]) | TBind n ps g b <- tops]
      se = SessionEnv
        { seProf = prof,
          seSigs = sigs,
          seStructs = structs,
          seTops = tops,
          seCapture = capture,
          seEligible = eligible,
          seSeeds = seeds,
          seOldBinds = oldBinds,
          seAliases = aliases,
          seEndless = endless,
          seClauseMap = clauseMap
        }
      ((tops', proof, sites, schemes, layouts, found), st) = runState (sessionRun se) (initialIEnv capture)
      uses = maybe found (earlierUses found . checkedUses) reused
      result = resultFromState st tops' proof sites schemes layouts sigs structs uses
      candidate
        | eligible && null (iErrs st) && null (iHoles st)
          && M.size schemes == M.size clauseMap && all closedScheme (M.elems schemes) =
            case reused of
              Just old | M.size seeds == M.size clauseMap -> Just old
              _ -> Just (rememberDefinitions contextKey tops schemes tops' uses)
        | otherwise = Nothing
  in (result, candidate, M.size seeds)

-- D11: builtins removed with no alias.  Their old names stay compile errors
-- that say what to write instead.
-- D11: no aliases.  sendArc was the last transitional alias (kept with a
-- warning until the freeze by the ARC amendment A2); it is an unbound name now.
removedBuiltins :: [(Name, String)]
removedBuiltins =
  [ ("sendArc", "removed before the v1.0 freeze: it was the deprecated alias of sendFrozen, ARC amendment A2; write sendFrozen"),
    ("arcLive", "moved in v1.0 to the debug-only Debug.arcLive (ARC amendment A4): it counts the runtime's internal message-lifetime entries, which Base does not specify; fpr commit refuses it"),
    ("intMax", "removed in v1.0: Int is exact and has no maximum; write the bound you mean, e.g. 2 ^ 62 - 1, the old value"),
    ("intMin", "removed in v1.0: Int is exact and has no minimum; write the bound you mean, e.g. 0 - 2 ^ 62, the old value"),
    ("Rc.retain", "removed in v1.0: Base has no user-visible refcounting (ARC amendment A4); a value lives as long as it is used"),
    ("Rc.release", "removed in v1.0: Base has no user-visible refcounting (ARC amendment A4); free Mem.alloc storage with Mem.free, and put short-lived values in Sys.arena (fn _ -> ...) so they are reclaimed when it returns")
  ] ++
  -- The Int-only Vector.Lin kernels moved under Vector.Lin.Experimental (audit
  -- N5, 15 Dec 2026). The old spelling is unbound, not aliased: an alias would
  -- keep the kernels in the frozen surface. Naming the new home in the error
  -- is the one thing a user who hit it needs, and costs no name in scope.
  [ ("Vector.Lin." ++ k, "moved in v1.0 to Vector.Lin.Experimental." ++ k ++ ", outside the 1.0 API (the Int-only kernels are experimental)")
  | k <- ["iota", "axpb", "shr", "minS", "maxS", "ges", "eqS", "zipAdd", "zipSub", "zipMul", "zipDiv", "zipMin", "zipMax", "zipLt", "zipEq", "dot", "scale", "absv", "gather", "blend", "slice", "burst"]
  ] ++
  -- One of each duplicate pair went (audit N5, 15 Dec 2026): `at` was `get` and
  -- `put` was `set` under a second name, with the same type and the same code.
  [ ("Vector.Lin.at", "removed in v1.0: it was a second name of Vector.Lin.get; write Vector.Lin.get"),
    ("Vector.Lin.put", "removed in v1.0: it was a second name of Vector.Lin.set; write Vector.Lin.set")
  ] ++
  -- The half-open folds no longer say "range": every range in std includes its
  -- upper end, and these stop before it (inconsistency audit, item 6).
  [ ("Int.foldRange", "renamed on 30 December 2026; it stops before its upper end, so write Int.foldUntil f z lo hi"),
    ("Int.forRange", "renamed on 30 December 2026; it stops before its upper end, so write Int.forUntil lo hi f")
  ]

-- D11 for a member of a std module: the twins that stopped the caller where
-- another function answers a Result left std on 25 December 2026 (the std
-- error policy, docs/2026-12-25-STD-ERROR-POLICY.md). The old name is unbound,
-- and the error says what to write.
--
-- A member's name inside the compiler carries its module (`callOrDie@hash`
-- natively, `T.callOrDie` in Sol), never the module's path. So the module is
-- known by members it still has: `callOrDie` asked of a module that defines
-- `callSure` and `callVia`. That reads the same on both hosts and needs no
-- file lookup; a program's own module shaped like std's gets the same advice,
-- which holds there too. An unqualified name is never matched: `put` and
-- `sync` are ordinary names in a program.
removedTwin :: (Name -> Bool) -> Name -> Maybe String
removedTwin defined n = do
  (member, other) <- memberOf n
  case [advice other | (m, siblings, advice) <- removedTwins, m == member, all (defined . other) siblings] of
    why : _ -> Just why
    [] -> Nothing
  where
    memberOf name = case break (== '@') name of
      (m, at@('@' : _)) -> Just (m, (++ at))
      _ -> case break (== '.') (reverse name) of
        (m, '.' : place) | not (null m), not (null place) -> Just (reverse m, ((reverse place ++ ".") ++))
        _ -> Nothing

removedTwins :: [(String, [String], (String -> String) -> String)]
removedTwins =
  [ ("sendOrDie", ["sendRetry", "sendSureResult"], \_ -> stop "send who message"),
    ("tellOrDie", ["tell", "tellSure"], \o -> stop (o "tell" ++ " actor message")),
    ("callOrDie", ["callSure", "callVia"], \o -> stop (o "callSure" ++ " me actor request")),
    ("put", ["tryPut", "tryPutAll"], \o -> gone ++ "write " ++ o "tryPut" ++ " key value db and handle its Result, or Result.unwrap of it to stop on a failure" ++ result),
    ("sync", ["trySync", "tryPut"], \o -> gone ++ "write " ++ o "trySync" ++ " db, which waits the same way and answers whether a posted write failed"),
    ("await", ["awaitResult", "stop"], \o -> gone ++ "write " ++ o "awaitResult" ++ " fd poller, which answers Err when the poller was stopped"),
    ("svcCall", ["svcCallRes", "withViewport"], \o -> stop (o "svcCallRes" ++ " me actor request")),
    ("portSync", ["portSyncRes", "withViewport"], \o -> stop (o "portSyncRes" ++ " me port")),
    ("serviceValue", ["svcCallRes", "withViewport"], \_ -> stop "Result.context label result"),
    -- The map names that said something else (inconsistency audit, item 16):
    -- `toMap` answered a SortedMap, and `update` was `alter` a second time.
    ("toMap", ["toSortedMap", "entries"], \o -> renamed ++ "it answers a SortedMap, so write " ++ o "toSortedMap" ++ " cmp m"),
    ("update", ["alter", "insertWith"], \o -> renamed ++ "it was a second name of " ++ o "alter" ++ "; write " ++ o "alter" ++ " key f m")
  ]
  where
    gone = "removed from std on 25 December 2026; "
    renamed = "removed from std on 30 December 2026; "
    result = ", with Result = use \"std/result\""
    stop call = gone ++ "to stop on a failure write Result.unwrap (" ++ call ++ ")" ++ result

-- Helpers

data SessionEnv = SessionEnv
  { seProf :: IProf,
    seSigs :: Sigs,
    seStructs :: Structs,
    seTops :: [STop],
    seCapture :: Maybe Namespace,
    seEligible :: Bool,
    seSeeds :: M.Map Name Scheme,
    seOldBinds :: [(Name, [SPat], [SGuard], SExpr)],
    -- the named records, without those that contain themselves, which are refused
    seAliases :: M.Map Name [(Name, Ty)],
    seEndless :: [Endless],
    seClauseMap :: M.Map Name [([SPat], [SGuard], SExpr)]
  }

sessionRun :: SessionEnv -> I ([STop], Either String (Maybe Evidence.Evidence), [ElaborationFact], M.Map Name Scheme, M.Map Name [Type], Uses)
sessionRun se0 = do
  let tops = seTops se0
      prof = seProf se0
      se = se0
      aliases = seAliases se
      clauseMap = seClauseMap se
  cons <- (\u -> M.union u builtinCons') <$> consEnv aliases tops
  let owning = owners tops
  modify (\st -> st {iTypeConstructors = constructorsByType cons, iOwners = owning})
  declared <- sigAnnEnv aliases tops
  let env0 = seSeeds se `M.union` declared `M.union` ipBuiltins prof
      -- group multi-clause binds under one name, preserving first-seen order
      bindNames = sessionOrdNub [n | TBind n _ _ _ <- tops]
      clausesOf n = M.findWithDefault [] n clauseMap
      -- `> expr.` top-level effects: inferred and rewritten in the
      -- HostedBytecode profile; the AOT driver owns them otherwise
      -- (empty list = rebuild leaves every TEval untouched)
      evals = if ipTopEvals prof then [e | TEval e <- tops] else []
      topSet = S.fromList bindNames
      availableGlobals = topSet `S.union` S.fromList [n | TSig n _ _ <- tops]
      nodes =
        [ (n, n, sessionOrdNub (concatMap (sessionClauseRefs topSet) (clausesOf n)))
          | n <- bindNames, M.notMember n (seSeeds se)
        ]
      sccs = stronglyConnComp nodes
  -- A definition in a later SCC is not in scope yet, but it is still a
  -- name the programmer can see: offer it as a spelling correction.
  modify (\st -> st {iTopNames = availableGlobals})
  (env, rwChunks) <-
    foldM
      (\(e, acc) ns -> do (e', rws) <- sessionInferSCC se cons (M.keysSet declared) e ns; pure (e', rws : acc))
      (env0, [])
      [ns | scc <- sccs, let ns = sessionFlatSCC scc]
  let rwBinds = seOldBinds se ++ concat (reverse rwChunks)
  -- `> expr.` errors get the same "in NAME:" treatment a clause gets,
  -- under the eval's ordinal -- otherwise they reach the sinks
  -- unprefixed, which is also unanchored, which leaked the raw
  -- statement-offset stamp instead of a file:line:col
  rwEvals <- forM (zip [1 :: Int ..] evals) $ \(evi, e) -> do
    nerrs0 <- length <$> gets iErrs
    r <- snd <$> inferE (ICtx env cons (seSigs se) prof S.empty M.empty (Just ("<eval " ++ show evi ++ ">")) M.empty M.empty M.empty 0) e
    modify $ \st ->
      let (old, new) = splitAt nerrs0 (iErrs st)
       in st {iErrs = old ++ map (Diag.inDefinition ("<eval " ++ show evi ++ ">")) new}
    pure r
  -- typed struct conformance
  sessionCheckStructConformance se env
  -- ?? markers -> traps: eta-wrap by the hole's ZONKED type so the
  -- pipeline before a functional hole runs first (args evaluate
  -- before the call in this strict language), then trap
  hz <- gets iHoles
  hzt <- mapM (\(n, t) -> (,) n <$> zonk t) hz
  -- zonk the recorded typed holes for reporting
  hs0 <- gets iHoles
  hs <- mapM (\(n, t) -> (,) n <$> prettyT t) hs0
  modify (\st -> st {iHolesP = hs})
  sessionRecordLinSigs bindNames owning env
  when (ipVectorLayouts prof) (prepareVectorEvidence rwBinds)
  -- resolve operator sites against the final substitution, then
  -- rebuild the top list with markers rewritten, in original order
  tgts <- resolveSites prof (seSigs se) env
  checkEqInstances
  checkMailboxTypes
  sessionRecheckDeclared
  layoutPlans <- gets iVecPlans
  let hiddenCount n = length (M.findWithDefault [] n layoutPlans)
  modify (\st -> st {iLinSigs = [(n, (replicate (hiddenCount n) LU ++ ps, r)) | (n, (ps, r)) <- iLinSigs st]})
  uses <- sessionUses hiddenCount
  let tops' = sessionRebuildTops se hzt availableGlobals tgts layoutPlans rwBinds rwEvals
  -- A refused record's name stood for a type of its own up to here, and what else was
  -- found may only follow from that.
  unless (null (seEndless se)) $
    modify (\st -> st {iErrs = map endlessError (seEndless se)})
  errors <- gets iErrs
  namedHoles <- gets (any (not . null . fst) . iHoles)
  let ok = null errors && not namedHoles
  -- Typed Core has the declared linear types alone: its lint compares shapes by those
  -- names (Frontend.Desugar.Typed.prepareChecked). That a type is linear because of a
  -- field matters to the check of the source only, which reads `iOwners`.
  proof <- if ok
    then finishEvidence zonk snapshotScheme (linShapeT (declaredLinear tops))
    else pure (Left "program did not pass source typechecking")
  sites <- sessionCollectSites (seCapture se) tgts
  (schemes, layouts) <- sessionFinalizeLayouts se ok env cons
  pure (tops', proof, sites, schemes, layouts, uses)

endlessError :: Endless -> Diag.Diagnostic
endlessError (Endless n field through) =
  Diag.aboutDefinition n $ Diag.diagnostic Diag.InferenceError Nothing $
    "the record " ++ visibleName n ++ " contains itself, in field " ++ field
      ++ (if null through then "" else " through " ++ intercalate " and " (map visibleName through))
      ++ ": a record's name only stands for its fields, and these would never end; "
      ++ "use a constructor instead, `" ++ own ++ " = Type (" ++ own ++ " { ... }).`"
  where own = bareName n -- as the module that declares it writes it

-- What the linearity checker reads of the types (Ownership.Shape.Uses): most of
-- it only where a value may be owned, so each is solved when it is asked for,
-- from the final substitution alone. `hidden` counts the layout arguments that
-- elaboration puts in front of a function's own.
sessionUses :: (Name -> Int) -> I Uses
sessionUses hidden = gets $ \st ->
  let solved = (initialIEnv Nothing) {iSub = iSub st, iRSub = iRSub st}
      shape t = sourceShapeT (iOwners st) (evalState (zonk t) solved)
      use n t = case (replicate (hidden n) LU, shape t) of
        (_ : _, LFn body held ps r) -> LFn body held (replicate (hidden n) LU ++ ps) r
        (layouts@(_ : _), s) -> LFn Unknown [] layouts s
        (_, s) -> s
      -- the latest comes first in `us`, and last under its mark
      uses = Lazy.mapWithKey (\n us -> Lazy.fromListWith (++) [((owner, here), [use n t]) | (owner, t, here) <- us])
   in Uses (Lazy.unionWith (Lazy.unionWith (++)) (uses (iEqInstances st)) (uses (iUses st)))
           (Lazy.map (map shape) (iFunctions st))
           (Lazy.map (map shape) (Lazy.union (iClauseTypes st) (Lazy.map (: []) (iDefTypes st))))

-- nub keeping first occurrences, O(n log n)
sessionOrdNub :: Ord a => [a] -> [a]
sessionOrdNub = go S.empty
  where
    go _ [] = []
    go seen (x : xs)
      | S.member x seen = go seen xs
      | otherwise = x : go (S.insert x seen) xs

sessionFlatSCC :: SCC a -> [a]
sessionFlatSCC (AcyclicSCC n) = [n]
sessionFlatSCC (CyclicSCC ns) = ns

sessionClauseRefs :: S.Set Name -> ([SPat], [SGuard], SExpr) -> [Name]
sessionClauseRefs topSet (ps, g, b) =
  let bound = S.fromList (concatMap patVars ps)
      gbound = S.union bound (S.fromList (concatMap gPatVars g))
      gPatVars (GPat p _) = patVars p
      gPatVars (GBool _) = []
      gExprs = [e | gd <- g, e <- case gd of GBool e' -> [e']; GPat _ e' -> [e']]
   in sessionTopRefs topSet gbound b ++ concatMap (sessionTopRefs topSet bound) gExprs

sessionTopRefs :: S.Set Name -> S.Set Name -> SExpr -> [Name]
sessionTopRefs topSet bound e = [n | n <- coll bound e, S.member n topSet]
  where
    coll bs = \case
      SMark _ x -> coll bs x
      SVar v | not (S.member v bs) -> [v]
      SApp a b -> coll bs a ++ coll bs b
      SLam ps x -> coll (bs <> S.fromList ps) x
      SBlock stmts fin -> gos bs stmts fin
      SCase s as -> coll bs s ++ concat [coll (bs <> S.fromList (patVars p)) x | (p, x) <- as]
      SBin _ a b -> coll bs a ++ coll bs b
      SUnary _ a -> coll bs a
      SProj x _ -> coll bs x
      SRec fs -> concatMap (coll bs . snd) fs
      SUpd m as -> coll bs m ++ concatMap (coll bs . snd) as
      STup es -> concatMap (coll bs) es
      SList es -> concatMap (coll bs) es
      SStrI segs -> concat [coll bs x | SegExpr x <- segs]
      SDelay x -> coll bs x
      SForce x -> coll bs x
      _ -> []
    gos bs [] fin = coll bs fin
    -- `size = size xs;` reads the top-level `size`: that is a dependency, so
    -- `size` is typed first and in scope there whatever the two are called
    gos bs (SBind n ps x : rest) fin = coll (bindingScope bs n ps x) x ++ gos (S.insert n bs) rest fin
    gos bs (SBindPat p x : rest) fin = coll bs x ++ gos (bs <> S.fromList (patVars p)) rest fin
    gos bs (SUnit x : rest) fin = coll bs x ++ gos bs rest fin

-- `written` is the set of names the programmer gave a signature to.  It
-- is NOT every name in env: a top-level bind whose name happens to match
-- a prelude builtin also finds a scheme there, and holding a definition
-- to a type nobody wrote would report a signature that does not exist.
sessionInferSCC :: SessionEnv -> TEnv -> S.Set Name -> TEnv -> [Name] -> I (TEnv, [(Name, [SPat], [SGuard], SExpr)])
sessionInferSCC se cons written env ns = do
  firstSite <- gets iNextSite
  -- monomorphic recursion within the SCC
  mvs <- mapM (const freshT) ns
  let recEnv = M.union (M.fromList (zip ns (map mono mvs))) env
  rws <- forM (zip ns mvs) $ \(n, mv) -> do
    -- clause coverage (Exhaust), reported after the clauses are typed
    -- so the anchor lands inside this binding.  Guarded clauses do not
    -- count as covering: the guard can still pass the value on.
    let cov =
          checkClauses
            (siblingsOf (conTable cons))
            n
            [(ps, not (null g)) | (ps, g, _) <- clauses n]
    res <- forM (zip [0 ..] (clauses n)) $ \(clauseIndex, (ps, g, b)) -> do
      nerrs0 <- gets (length . iErrs)
      -- params: PSig gets its sig's record type; others infer
      (ptys, penvs, patterns) <- unzip3 <$> mapM (sessionInferParam se cons) ps
      let baseCtx = ICtx recEnv cons (seSigs se) (seProf se) S.empty M.empty (Just n) M.empty M.empty (M.restrictKeys env (S.fromList ns)) 0
      ctx <- extendScoped Evidence.ClauseParameter (M.unions penvs) baseCtx
      forM_ (zip [0 ..] patterns) $ \(i, pat) -> rememberPattern (ParameterOf n clauseIndex i) (bindPattern (icLocalIds ctx) pat)
      -- guards run left to right; a pattern guard's binds are in
      -- scope for the guards to its right and for the body
      (ctx2, g') <-
        foldM
          ( \(cx, acc) (guardIndex, gd) -> case gd of
              GBool ge -> do
                (tg, ge') <- inferE cx ge
                unify ("guard of " ++ n) tg tBool
                pure (cx, acc ++ [GBool ge'])
              GPat p ge -> do
                (tg, ge') <- inferE cx ge
                (tp, benv, pat) <- inferPattern cons p
                unify ("pattern guard of " ++ n) tg tp
                nextCtx <- extendScoped Evidence.GuardBinding benv cx
                rememberPattern (GuardOf n clauseIndex guardIndex) (bindPattern (icLocalIds nextCtx) pat)
                pure (nextCtx, acc ++ [GPat p ge'])
          )
          (ctx, [])
          (zip [0 ..] g)
      (tb, b') <- inferE ctx2 b
      declaredOrRec n mv (foldr TFn tb ptys)
      -- prefix errors this clause produced with the bind name
      modify $ \st ->
        let (old, new) = splitAt nerrs0 (iErrs st)
         in st {iErrs = old ++ map (Diag.inDefinition n) new}
      pure (n, ps, g', b')
    -- anchor the coverage report at the first clause's body: iHere is
    -- an inferE-scoped mark and has been restored by now, so without
    -- this the message arrives with no file:line at all
    unless (null cov) $ do
      old <- gets iHere
      modify (\s -> s {iHere = firstMark (clauses n)})
      mapM_ (reportIn n Diag.CoverageError) cov
      modify (\s -> s {iHere = old})
    pure res
  constrainCarrierSites (seSigs se) firstSite
  sessionDefaultNumeric
  forM_ (zip ns mvs) $ \(n, t) -> do
    actual <- gets (M.lookup n . iDefTypes)
    tz <- zonk (maybe t id actual)
    modify (\st -> st {iDefTypes = M.insert n tz (iDefTypes st)})
    -- said where the definition stands and as its own, as the coverage
    -- report is: outside a body there is no owner and no place
    (oldHere, oldOwner) <- gets (\s -> (iHere s, iCurrentOwner s))
    modify (\s -> s {iHere = firstMark (clauses n), iCurrentOwner = Just n})
    reserveToString n tz
    modify (\s -> s {iHere = oldHere, iCurrentOwner = oldOwner})
  -- generalize against the OUTER env
  newEnv <- forM (zip ns mvs) $ \(n, mv) -> do
    sc <- case M.lookup n env of
      Just declared -> pure declared -- keep the declared scheme
      Nothing -> generalize env mv
    pure (n, sc)
  pure (M.union (M.fromList newEnv) env, concat rws)
  where
    clauses n = M.findWithDefault [] n (seClauseMap se)
    firstMark cls = case [o | (_, _, SMark o _) <- cls] of (o : _) -> Just (SourceOffset o); [] -> Nothing
    declaredOrRec n mv t = case M.lookup n env of
      Just declared -> do
        dt <- instantiate declared
        unifyDeclared n dt t
        -- Record the body type for layout evidence without connecting
        -- the recursion placeholder. Signed recursive groups retain
        -- their existing declared-call typing (including unsafe mailbox
        -- protocols); only layout-bearing references instantiate this
        -- actual type together with their evidence obligations.
        if ipVectorLayouts (seProf se) || maybe False (const True) (seCapture se)
          then do
            previous <- gets (M.lookup n . iDefTypes)
            case previous of
              Just actual -> unify ("vector definition of " ++ n) actual t
              Nothing -> modify (\st -> st {iDefTypes = M.insert n t (iDefTypes st)})
          else modify (\st -> st {iClauseTypes = M.insertWith (++) n [t] (iClauseTypes st)})
        -- ... and only now, with the clause fully constrained, ask
        -- whether a WRITTEN signature was actually earned
        when (n `S.member` written) $ do
          checkDeclared n declared t
          modify (\s -> s {iDeferredDeclarations = (n, declared, t) : iDeferredDeclarations s})
      Nothing -> unify ("definition of " ++ n) mv t

-- numeric defaulting BEFORE generalization: an ARITH/ORDERED-CMP
-- site still at an unbound non-carrier var here must pin to Int
-- now — otherwise the scheme generalizes while the site compiles
-- as the Int primitive.  ONLY those: an ==/!= site at a TV stays
-- polymorphic (generic veq, exactly as before floats), and a
-- str! site at a TV is a polymorphic interpolation ("{x}" in a
-- generic helper) whose marker simply strips -- defaulting
-- either would Int-pin every generic function that compares or
-- interpolates its argument.
--
-- Every such site of EVERY earlier group is still considered (a later
-- group's defaulting can pin an earlier site), but only through the
-- worklist of sites that may still be a bare variable: a site leaves
-- it once its zonked type is not a variable, which can never revert.
-- Same sites, same order (ascending), same unifications as scanning
-- the whole site map; solved sites were no-ops there.
sessionDefaultNumeric :: I ()
sessionDefaultNumeric = do
  sites <- gets iSites
  reps <- carrierReps
  pending <- gets iPendingNumeric
  forM_ (IS.toList pending) $ \k -> forM_ (IM.lookup k sites) $ \(_, t0) -> do
    modify' (\st -> st {iDefaultWork = iDefaultWork st + 1})
    t <- zonk t0
    case t of
      TV v | not (IM.member v reps) -> unify "numeric default" (TV v) tInt
      _ -> pure ()
    t' <- zonk t0
    case t' of
      TV _ -> pure ()
      _ -> modify' (\st -> st {iPendingNumeric = IS.delete k (iPendingNumeric st)})

sessionInferParam :: SessionEnv -> TEnv -> SPat -> I (Type, TEnv, PatternInfo)
sessionInferParam se cons p = case p of
  PSig n sg ->
    sessionSigRecType se sg >>= \case
      Nothing -> do
        report ("I can't find a sig `" ++ sg ++ "` for the parameter `" ++ n ++ "`." ++ didYouMean (closest sg (M.keys (seSigs se))))
        a <- freshT
        pure (a, M.singleton n (mono a), PatternInfo p a [] M.empty)
      Just (t, mcarrier) -> do
        forM_ mcarrier $ \cv -> addCarrier cv (Carrier n sg t)
        pure (t, M.singleton n (mono t), PatternInfo p t [] M.empty)
  _ -> inferPattern cons p

sessionSigRecType :: SessionEnv -> Name -> I (Maybe (Type, Maybe Int))
sessionSigRecType se sg = case M.lookup sg (seSigs se) of
  Nothing -> pure Nothing
  Just fields -> do
    (mk, tbl) <- foldM step (id, M.empty) fields
    tl <- freshR
    let carrier = case M.lookup "t" tbl of Just (TV v) -> Just v; _ -> Nothing
    pure (Just (TRec (mk tl), carrier))
  where
    step (acc, tbl) (f, mty) = case mty of
      Nothing -> do t <- freshT; pure (acc . RExt f t, tbl)
      Just ty -> do (t, tbl') <- tyToTypeA (seAliases se) tbl ty; pure (acc . RExt f t, tbl')

-- typed conformance: for struct N implementing Sig, each declared
-- sig field type must unify with an instantiation of N.f's inferred
-- scheme — under ONE shared var table per struct/sig pair, so the
-- carrier `t` is consistent across the sig's fields
sessionCheckStructConformance :: SessionEnv -> TEnv -> I ()
sessionCheckStructConformance se env =
  forM_ (M.toList (seStructs se)) $ \(sn, (declSigs, _fields)) ->
    forM_ declSigs $ \sg -> do
      _ <-
        foldM
          ( \tbl (f, mty) -> case (mty, M.lookup (sn ++ "." ++ f) env) of
              (Just ty, Just sc) -> do
                have <- instantiate sc
                (want, tbl') <- tyToTypeA (seAliases se) tbl ty
                unify ("struct " ++ sn ++ " field ." ++ f ++ " vs sig " ++ sg) have want
                pure tbl'
              _ -> pure tbl
          )
          M.empty
          (M.findWithDefault [] sg (seSigs se))
      pure ()

-- record pretty schemes for reporting (user binds, in file order),
-- and the same types as LINEARITY SHAPES (Ownership.Shape.signature),
-- so the checker can enforce exactly-once on Vec/Handle params even
-- when the user wrote no signature (the audited unannotated-main hole)
sessionRecordLinSigs :: [Name] -> Owners -> TEnv -> I ()
sessionRecordLinSigs bindNames owning env =
  forM_ bindNames $ \n ->
    forM_ (M.lookup n env) $ \sc -> do
      t <- instantiate sc
      p <- prettyT t
      tz <- zonk t
      modify (\s -> s {iNotes = iNotes s ++ [(n, p)], iInterfaces = iInterfaces s ++ [(n, tz)],
                       iLinSigs = iLinSigs s ++ [(n, signature (sourceShapeT owning tz))]})

-- Operator/member resolution can add constraints after an early written
-- signature check. Revalidate successful programs against the final
-- solution in an isolated state; keep existing error ordering and the
-- inference fresh supply unchanged.
sessionRecheckDeclared :: I ()
sessionRecheckDeclared = do
  validBeforeFinalCheck <- gets (null . iErrs)
  when validBeforeFinalCheck $ do
    st <- get
    let checks = reverse (iDeferredDeclarations st)
        verify = forM_ checks $ \(n, sc, t) -> do
          before <- gets (length . iErrs)
          checkDeclared n sc t
          modify (\s -> let (old, new) = splitAt before (iErrs s)
                         in s {iErrs = old ++ map (Diag.inDefinition n) new})
        final = execState verify st
    modify (\s -> s {iErrs = iErrs final})
  modify (\s -> s {iDeferredDeclarations = []})

sessionRebuildTops :: SessionEnv -> [(String, Type)] -> S.Set Name -> IM.IntMap OpTarget -> M.Map Name [Type]
                   -> [(Name, [SPat], [SGuard], SExpr)] -> [SExpr] -> [STop]
sessionRebuildTops se hzt availableGlobals tgts layoutPlans rwBinds rwEvals =
  reverse (snd (foldl' (\(st', acc) t -> let (st2, t') = rebuild st' t in (st2, t' : acc)) ((rwEvals, fmap reverse rwMap), []) (seTops se)))
  where
    hidden n = [PVar (layoutParam n i) | i <- [0 .. length (M.findWithDefault [] n layoutPlans) - 1]]
    rwMap = M.fromListWith (++) [(n, [(ps, g, b)]) | (n, ps, g, b) <- rwBinds]
    trapFor t =
      let nA = length (trapArguments (anonymousTrap t))
          body = SApp (SVar "error") (SStrI [SegStr (trapMessage AnonymousHole)])
       in if nA == 0 then body else SLam ["?h"] body
    lookupK k xs = if k >= 0 && k < length xs then Just (xs !! k) else Nothing
    fixT e = case e of
      SApp (SVar "?trap!") (SInt k) | Just (_, t) <- lookupK (fromIntegral k) hzt -> trapFor t
      _ -> e
    apE = everyE fixT . applySites availableGlobals tgts
    everyE f = go'
      where
        go' e = f (step' e)
        step' e = case e of
          SMark o x -> SMark o (go' x)
          SApp a b -> SApp (go' a) (go' b)
          SLam ps x -> SLam ps (go' x)
          SBlock stmts fin -> SBlock (map goS stmts) (go' fin)
          SCase sc as -> SCase (go' sc) [(p, go' x) | (p, x) <- as]
          SBin o a b -> SBin o (go' a) (go' b)
          SUnary o a -> SUnary o (go' a)
          SProj x fdn -> SProj (go' x) fdn
          SRec fs -> SRec [(fdn, go' x) | (fdn, x) <- fs]
          SUpd m as -> SUpd (go' m) [(fdn, go' x) | (fdn, x) <- as]
          STup es -> STup (map go' es)
          SList es -> SList (map go' es)
          SStrI segs -> SStrI [case sg of SegExpr x -> SegExpr (go' x); other -> other | sg <- segs]
          SDelay x -> SDelay (go' x)
          SForce x -> SForce (go' x)
          other -> other
        goS (SBind n ps x) = SBind n ([v | PVar v <- hidden n] ++ ps) (go' x)
        goS (SBindPat p x) = SBindPat p (go' x)
        goS (SUnit x) = SUnit (go' x)
    rebuild (evs, bnds) t = case t of
      TEval _ -> case evs of
        (e : rest) -> ((rest, bnds), TEval (apE e))
        [] -> ((evs, bnds), t)
      TBind n _ _ _ -> case M.lookup n bnds of
        Just ((ps, g, b) : more) ->
          ((evs, M.insert n more bnds), TBind n (hidden n ++ ps) (map (mapGuardE apE) g) (apE b))
        _ -> ((evs, bnds), t)
      TSig n (ps, r) pre -> ((evs, bnds), TSig n (replicate (length (hidden n)) (TCon "String" []) ++ ps, r) (replicate (length (hidden n)) Nothing ++ pre))
      _ -> ((evs, bnds), t)

sessionCollectSites :: Maybe Namespace -> IM.IntMap OpTarget -> I [ElaborationFact]
sessionCollectSites Nothing _ = pure []
sessionCollectSites (Just _) tgts = do
  checkedSites <- gets iSites
  marks <- gets iSiteMarks
  origins <- gets iSiteExpressions
  forM (IM.toList tgts) $ \(site, target) -> do
    let (op, ty) = checkedSites IM.! site
    solved <- zonk ty
    target' <- case target of
      OpVector b e -> OpVector b <$> mapLayoutEvidenceM zonk e
      OpDeclaredVector e -> OpDeclaredVector <$> mapLayoutEvidenceM zonk e
      OpDictionary name es -> OpDictionary name <$> mapM (mapLayoutEvidenceM zonk) es
      other -> pure other
    pure (ElaborationFact site op solved target' (maybe Nothing id (IM.lookup site marks)) (IM.lookup site origins))

sessionFinalizeLayouts :: SessionEnv -> Bool -> TEnv -> TEnv -> I (M.Map Name Scheme, M.Map Name [Type])
sessionFinalizeLayouts se ok env cons = case seCapture se of
  Just _ | ok -> do
    schemes <- traverse snapshotScheme env
    layouts <- gets iVecPlans >>= traverse (mapM zonk)
    contracts <- M.traverseWithKey (\name requirements -> do
      locals <- gets iLocalLayoutSchemes
      sc <- case M.lookup name locals of
        Just local -> pure local
        Nothing -> do
          defs <- gets iDefTypes
          case M.lookup name defs of
            Just fn -> generalize M.empty fn
            Nothing -> error ("missing checked layout definition: " ++ name)
      let Forall vs rs fn = sc
      calling <- snapshotScheme (Forall vs rs (foldr (TFn . TLayout) fn requirements))
      localIds <- gets iLocalLayoutBindings
      let owner = maybe (GlobalLayout name) LocalLayout (M.lookup name localIds)
      pure (LayoutContract owner calling requirements)) layouts
    matches <- gets iPatterns >>= traverse (mapPatternTypesM (\t -> do z <- zonk t; force z `seq` pure z))
    constructors <- traverse snapshotScheme cons
    modify (\st -> st {iLayoutContracts = contracts, iPatterns = matches, iConstructorSchemes = constructors})
    pure (schemes, layouts)
  _ | seEligible se -> do
        -- Closed schemes have no solver variables to zonk; their bound
        -- IDs are instantiated afresh by every later checking run.
        let bindings = M.restrictKeys env (M.keysSet (seClauseMap se))
        pure (bindings, M.empty)
    | otherwise -> pure (M.empty, M.empty)
