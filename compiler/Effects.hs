{-# LANGUAGE LambdaCase #-}

-- Intent: Effects, coeffects and purity. `checkEffects` (and `checkEffectsIn`, with
-- what a front end knows of its files) finds what every function does and holds it
-- against what its signature says; `lowerCoeffects` and `lowerEffects` then turn
-- contexts and handlers into hidden arguments, so the passes after them, inference
-- included, see ordinary functions. An error about an effect has to be found here,
-- in the source's own terms: later ones can only name the hidden argument.
--
-- Static checking and lowering for restricted coeffects, algebraic effects,
-- and explicit purity contracts (docs/2026-12-02-EFFECTS-PROPOSAL.md).
--
-- Milestone 1 — Explicit contracts & static checking:
--   1. Duplicate `coeffect`/`effect` declarations, name collisions, and
--      duplicate operations within an `effect`.
--   2. Unknown or misclassified coeffect/effect names in signature clauses,
--      and conflicting `| pure` alongside non-empty `| coeffect`/`| effect`.
--   3. Transitive static contract verification for every checked function,
--      walking through unchecked helpers so helpers cannot launder obligations,
--      and conservative `| pure` enforcement against impure primitives.
--
-- Milestone 2 — Scoped provisioning (`with` / `get`):
--   4. Scope-aware checking for `get C` and `with [managed] prov as C in { body }`.
--   5. Hidden context-argument lowering (`lowerCoeffects`), managed provider
--      acquire/release lifecycle, and `sol --requirements` reporting.
--
-- Milestone 3 — Scoped handlers (`perform`, `handle ... in`, `forward`, `exit`):
--   6. Scope-aware checking for `perform Eff.op args`, `forward Eff.op args`,
--      `exit val`, and pattern-matching `handle ... in { ... }` blocks:
--      - Validates effect/operation existence, operation arity, and complete
--        operation coverage for each handled effect.
--      - Masks the current handler inside its own arms so `forward Eff.op`
--        delegates to an outer handler without accidental recursion.
--      - Locally discharges completely handled effects from the body's outward
--        contract (including inside `| pure` functions).
--   7. Handler-record lowering:
--      - Effects lower to typed handler records passed as hidden leading
--        arguments right after coeffects.
--      - Non-exiting effects resume directly with zero continuation overhead.
--      - Effects whose handlers use `exit` lower through tagged `Result`
--        outcomes (including nested exiting handlers with distinct return types
--        and automatic managed-provider cleanup on `exit`).
module Effects
  ( EffectContract (..),
    HofEffectSig (..),
    EffectResult (..),
    checkEffects,
    checkEffectsTrusting,
    checkEffectsIn,
    EffectEnv (..),
    defaultEffectEnv,
    desugarHandledParams,
    ioEffect,
    ioLabels,
    isIOLabel,
    solPrimitiveLabels,
    lowerCoeffects,
    lowerEffects,
    lowerEffectsTraced,
    formatRequirementsReport,
    formatCapabilityReport,
    formatBlockRequirements,
    formatEffectsReport,
    formatPlanReport,
    formatMutationReport,
    withoutDeferredWork,
    solPrimitiveClasses,
    className,
    happensNow,
    effectContracts,
    hofEffectSigs,
    declaredCoeffects,
    declaredEffects,
    usesEffectSurface,
    fileHasEffects,
  )
where

import Control.Monad.State.Strict (State, evalState, get, put)
import Core.Syntax (Name)
import Data.Char (toLower)
import Data.Graph (SCC (..), stronglyConnComp)
import Frontend.LinearTypes (owners)
import Frontend.Linearity (shapeOfTyIn)
import Frontend.Normalize (effectiveFeatures, fileFeatures)
import Frontend.Paths (shapeTyTable)
import Data.List (foldl', intercalate, isInfixOf, isPrefixOf, nub, sort, (\\))
import Data.Functor.Const (Const (..))
import Data.Maybe (fromMaybe)
import qualified Data.Map.Strict as M
import Data.Sequence (Seq (..))
import qualified Data.Sequence as Seq
import qualified Data.Set as S
import Diagnostic.Suggest (closest, didYouMean)
import Diagnostic.Syntax
  ( Diagnostic,
    DiagnosticCode (EffectError),
    aboutDefinition,
    diagnostic,
    diagnosticBody,
    inDefinition,
    unhashed,
  )
import Frontend.Syntax
  ( SExpr (..),
    SGuard (..),
    SHandlerArm (..),
    SPat (..),
    MutClass (..),
    SStmt (..),
    STop (..),
    Seg (..),
    Ty (..),
    mapGuardE,
  )
import Frontend.Traverse (bindingScope, bindsFunction, isFallthrough, patVars, sFree, scopedChildren, transformEP, unmark)
import Ownership.Shape (isLin, writtenName)

data EffectContract = EffectContract
  { ecCoeffects :: S.Set Name,
    ecEffects :: S.Set Name,
    ecPure :: Bool,
    ecChecked :: Bool,
    -- `| effect IO`: the function may reach raw I/O (an impure primitive).
    -- IO is built in, has no operations, and is never lowered.
    ecIO :: Bool,
    -- `| trusted pure`: the purity is believed, not checked; allowed only
    -- in modules on the trust list (v1.0 Q3, option A1)
    ecTrusted :: Bool,
    -- `| effect IO.Fs`: the kinds of raw I/O the function may reach, where
    -- its signature names them in place of all of `IO`. Like IO they have
    -- no operations and are never lowered.
    ecIOLabels :: S.Set Name
  }
  deriving (Eq, Show)

-- Milestone 5: restricted higher-order effect/coeffect parameter propagation.
data HofEffectSig = HofEffectSig
  { hofCoeffectVars :: S.Set Name,
    hofEffectVars :: S.Set Name,
    hofParamCoeffects :: M.Map Int (S.Set Name),
    hofParamEffects :: M.Map Int (S.Set Name),
    hofParamCoeffectVars :: M.Map Int (S.Set Name),
    hofParamEffectVars :: M.Map Int (S.Set Name)
  }
  deriving (Eq, Show)

emptyHofSig :: HofEffectSig
emptyHofSig = HofEffectSig S.empty S.empty M.empty M.empty M.empty M.empty

hasHofInfo :: HofEffectSig -> Bool
hasHofInfo h =
  not (S.null (hofCoeffectVars h))
    || not (S.null (hofEffectVars h))
    || not (M.null (hofParamCoeffects h))
    || not (M.null (hofParamEffects h))
    || not (M.null (hofParamCoeffectVars h))
    || not (M.null (hofParamEffectVars h))

data EffectResult = EffectResult
  { effectDiagnostics :: [Diagnostic],
    effectContractsMap :: M.Map Name EffectContract,
    effectHofMap :: M.Map Name HofEffectSig,
    effectDeclaredCoeffects :: M.Map Name Ty,
    effectDeclaredEffects :: M.Map Name [(Name, Ty)],
    effectExitingEffects :: S.Set Name,
    -- functions without a declared contract whose requirements were
    -- inferred (scripts amendment, proposal A)
    effectInferred :: S.Set Name,
    -- callback parameters handled by their function (whole program)
    effectHandledParams :: M.Map Name (M.Map Int ([Name], [Name])),
    -- the kinds of raw I/O each function without a contract may reach
    -- (`IO` itself for a primitive no label describes); functions that
    -- reach none are left out
    effectIOLabels :: M.Map Name (S.Set Name)
  }
  deriving (Show)

declaredCoeffects :: [STop] -> M.Map Name Ty
declaredCoeffects tops = M.fromList [(n, t) | TCoeffect n t <- tops]

declaredEffects :: [STop] -> M.Map Name [(Name, Ty)]
declaredEffects tops = M.fromList [(n, ops) | TEffect n ops <- tops]

effectContracts :: [STop] -> M.Map Name EffectContract
effectContracts tops =
  M.fromListWith mergeContract
    [ (n, contract)
      | TSig n _ pres <- tops,
        let contract = parseContract pres,
        ecChecked contract
    ]
  where
    parseContract pres =
      let coeffs = S.fromList [c | Just ("$coeffect", SVar c) <- pres]
          effsAll = S.fromList [e | Just ("$effect", SVar e) <- pres]
          isIO = S.member ioEffect effsAll
          labels = S.filter isIOLabel effsAll
          effs = S.delete ioEffect effsAll `S.difference` labels
          isPure = any (\case Just ("$pure", _) -> True; _ -> False) pres
          isTrusted = any (\case Just ("$trustedPure", _) -> True; _ -> False) pres
          checked = isPure || isIO || not (S.null coeffs) || not (S.null effs) || not (S.null labels)
       in EffectContract coeffs effs isPure checked isIO isTrusted labels
    mergeContract a b =
      EffectContract
        { ecCoeffects = ecCoeffects a `S.union` ecCoeffects b,
          ecEffects = ecEffects a `S.union` ecEffects b,
          ecPure = ecPure a || ecPure b,
          ecChecked = ecChecked a || ecChecked b,
          ecIO = ecIO a || ecIO b,
          ecTrusted = ecTrusted a || ecTrusted b,
          ecIOLabels = ecIOLabels a `S.union` ecIOLabels b
        }

-- Whether a program has anything for this pass to do: an effect or coeffect
-- declaration, a contract clause (`| pure`, `| effect IO` and the callback
-- clauses included), or a file with the `effects` feature on. A program with
-- none of these has no effect nodes either (the parser admits them only
-- under the feature), so checking finds nothing and lowering is the
-- identity; callers skip both
-- (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md §2).
usesEffectSurface :: [STop] -> Bool
usesEffectSurface = any $ \case
  TCoeffect {} -> True
  TEffect {} -> True
  TOpClass {} -> True
  TSig n (_, ty) pres -> profileHasEffects n ty || any clause pres
  _ -> False
  where
    clause = \case
      Just (k, _) -> S.member k contractKeys
      Nothing -> False
    profileHasEffects n = \case
      TCon lang fs | n == "$profile" || "$module" `isInfixOf` n, lang /= "Unit" ->
        "effects" `elem` effectiveFeatures (if lang == "$default" then "base" else lang) [f | TCon f [] <- fs]
      _ -> False

-- Whether a file has the `effects` feature: its profile line lists it (or the
-- project default it relied on did). Sol opts in like every other profile
-- (v1 goal amendment 8 Dec 2026 §1.2): `profile sol, effects.`.
fileHasEffects :: FilePath -> [STop] -> Bool
fileHasEffects path tops = "effects" `elem` fileFeatures path tops

contractKeys :: S.Set String
contractKeys =
  S.fromList
    [ "$effect", "$coeffect", "$pure", "$trustedPure", "$effectVar", "$coeffectVar",
      "$paramEffect", "$paramCoeffect", "$paramEffectVar", "$paramCoeffectVar", "$paramPure", "$pureCallback" ]

-- The built-in effect of raw I/O (v1.0 Q3, option A3).
ioEffect :: Name
ioEffect = "IO"

-- The built-in labels: `IO` by the kind of thing touched
-- (docs/2026-12-31-DIRECT-CALLS-WITH-TRACKED-EFFECTS-INTENT.md, section 3).
-- A primitive carries none, one or two of them. They are inferred for every
-- function, shown in the reports, and checked where a signature lists them.
-- `IO` covers them all, so a contract that lists `IO` means what it did.
-- Nothing handles a label, and nothing is lowered for one.
ioLabels :: [Name]
ioLabels = ["IO.Proc", "IO.Fs", "IO.Net", "IO.Env", "IO.Clock", "IO.Console", "IO.Serial"]

isIOLabel :: Name -> Bool
isIOLabel = (`elem` ioLabels)

-- `IO` or one of its labels: the names of the built-in effect
builtinEffect :: Name -> Bool
builtinEffect e = e == ioEffect || isIOLabel e

hofEffectSigs :: [STop] -> M.Map Name HofEffectSig
hofEffectSigs tops =
  M.fromListWith mergeHof
    [ (n, h)
      | TSig n _ pres <- tops,
        let h = parseHof pres,
        hasHofInfo h
    ]
  where
    parseHof pres =
      HofEffectSig
        { hofCoeffectVars = S.fromList [v | Just ("$coeffectVar", SStrI [SegStr v]) <- pres],
          hofEffectVars = S.fromList [v | Just ("$effectVar", SStrI [SegStr v]) <- pres],
          hofParamCoeffects = M.fromListWith S.union [(fromInteger i, S.singleton c) | Just ("$paramCoeffect", STup [SInt i, SVar c]) <- pres],
          hofParamEffects = M.fromListWith S.union [(fromInteger i, S.singleton e) | Just ("$paramEffect", STup [SInt i, SVar e]) <- pres, not (builtinEffect e)],
          hofParamCoeffectVars = M.fromListWith S.union [(fromInteger i, S.singleton v) | Just ("$paramCoeffectVar", STup [SInt i, SStrI [SegStr v]]) <- pres],
          hofParamEffectVars = M.fromListWith S.union [(fromInteger i, S.singleton v) | Just ("$paramEffectVar", STup [SInt i, SStrI [SegStr v]]) <- pres]
        }
    mergeHof a b =
      HofEffectSig
        { hofCoeffectVars = hofCoeffectVars a `S.union` hofCoeffectVars b,
          hofEffectVars = hofEffectVars a `S.union` hofEffectVars b,
          hofParamCoeffects = M.unionWith S.union (hofParamCoeffects a) (hofParamCoeffects b),
          hofParamEffects = M.unionWith S.union (hofParamEffects a) (hofParamEffects b),
          hofParamCoeffectVars = M.unionWith S.union (hofParamCoeffectVars a) (hofParamCoeffectVars b),
          hofParamEffectVars = M.unionWith S.union (hofParamEffectVars a) (hofParamEffectVars b)
        }

tyArity :: Ty -> Int
tyArity (TArrT _ b) = 1 + tyArity b
tyArity _ = 0

-- Summary of a callback argument passed at a higher-order call site.
data ArgSummary
  = ArgVar Name
  | ArgLocal Name -- a parameter or local of the enclosing function
  | ArgLam [Site]
  | ArgOther
  deriving (Eq, Show)

-- An occurrence inside a binding body, paired with the locally provided
-- coeffects and locally handled effects in scope at that point.
data Site
  = SiteRef (S.Set Name) (S.Set Name) Name
  | SiteGet (S.Set Name) Name
  | SiteWith Name
  | SitePerform Bool Bool (S.Set Name) Name Name Int -- isForward, inHandler, handE, eff, op, argCount
  | SiteHandle [(Name, Name, Int)] -- (eff, op, patCount)
  | SiteExit Bool -- inHandler
  | SiteCall (S.Set Name) (S.Set Name) Name [(Int, ArgSummary)] -- (provC, handE, callee, indexed args)
  deriving (Eq, Show)

builtinHofCallbacks :: M.Map Name (S.Set Int)
builtinHofCallbacks =
  M.fromList
    [ ("map", S.singleton 0),
      ("filter", S.singleton 0),
      ("foldl", S.singleton 0),
      ("List.map", S.singleton 0),
      ("List.filter", S.singleton 0),
      ("List.fold", S.singleton 0),
      ("List.find", S.singleton 0),
      ("List.any", S.singleton 0),
      ("List.all", S.singleton 0),
      ("Vector.Lin.map", S.singleton 0),
      ("Vector.Lin.filter", S.singleton 0),
      ("Vector.Lin.fold", S.singleton 0),
      ("Int.fold", S.singleton 0),
      ("Int.foldUntil", S.singleton 0),
      ("Int.times", S.singleton 1),
      ("Int.forUntil", S.singleton 2)
    ]

-- | What the checker is told about names: which come from modules on the
-- trust list (the prelude and `approvedLibraries`; only they may declare
-- `| trusted pure`), and which come from a library module rather than the
-- program being compiled (a library function with requirements must declare
-- its contract; the program's own functions have theirs inferred).
--
-- `envPlain` says which names are defined in a file WITHOUT the `effects`
-- feature. Such a file may use another file's pure and `IO`-only names, but
-- not one whose contract or callback type needs a named effect or coeffect
-- (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md §3).
data EffectEnv = EffectEnv
  { envTrusted :: Name -> Bool,
    envLibrary :: Name -> Bool,
    envPlain :: Name -> Bool,
    -- the mutation class of a primitive, where the profile has a table
    envClass :: Name -> Maybe MutClass,
    -- the labels of a primitive, where the profile has a table: `IO` alone
    -- for one no label describes, none for one that only passes work on.
    -- An impure primitive the table leaves out counts as `IO`.
    envLabels :: Name -> Maybe (S.Set Name)
  }

defaultEffectEnv :: EffectEnv
defaultEffectEnv = EffectEnv (const False) (const False) (const False) (const Nothing) (const Nothing)

-- | Check with nothing trusted: `| trusted pure` is refused everywhere.
checkEffects :: S.Set Name -> [STop] -> EffectResult
checkEffects impurePrims = checkEffectsIn impurePrims defaultEffectEnv

checkEffectsTrusting :: S.Set Name -> (Name -> Bool) -> [STop] -> EffectResult
checkEffectsTrusting impurePrims isTrustedName = checkEffectsIn impurePrims defaultEffectEnv {envTrusted = isTrustedName}

checkEffectsIn :: S.Set Name -> EffectEnv -> [STop] -> EffectResult
checkEffectsIn impurePrims env tops0 =
  let ctx = buildCheckCtx impurePrims env tops0
      diags =
        checkEffectDecls ctx
          ++ concatMap (checkEffectSig ctx) (ccTops ctx)
          ++ checkTrustErrs ctx
          ++ checkLibraryContracts ctx
          ++ checkFeatureBoundary ctx
          ++ checkEffectBodies ctx
          ++ lambdaExitErrors (ccAllContracts ctx) (ccHofMap ctx) (ccTops ctx)
          ++ stageErrors (ccTops ctx)
          ++ linearCoeffectErrors (ccTops ctx)
          ++ managedEscapeErrors (ccAllContracts ctx) (ccTops ctx)
          ++ capabilityErrors (ccAllContracts ctx) (ccTops ctx)
          ++ checkCapInfer ctx
          ++ mutationErrors (envClass env) (ccTops ctx)
   in EffectResult
        { effectDiagnostics = diags,
          effectContractsMap = ccAllContracts ctx,
          effectHofMap = ccHofMap ctx,
          effectDeclaredCoeffects = ccCoeffMap ctx,
          effectDeclaredEffects = ccEffMap ctx,
          effectExitingEffects = ccExitingSet ctx,
          effectInferred = M.keysSet (ccInferredContracts ctx),
          effectHandledParams = ccHandledParams ctx,
          effectIOLabels = ccIOLabels ctx
        }

-- | The first of some searches to find something, in order. They share their
-- state (what has been visited): each starts from what the ones before it
-- left, and once one finds something the rest do not run.
firstFound :: Monad m => [m (Maybe a)] -> m (Maybe a)
firstFound [] = pure Nothing
firstFound (m : ms) = m >>= maybe (firstFound ms) (pure . Just)

--------------------------------------------------------------------------------
-- Handled callback parameters (a function that handles its callback's effect)
--------------------------------------------------------------------------------

-- A callback parameter whose concrete effect or coeffect the function itself
-- does not list is handled inside it:
--
--   onHost : (Unit -> a | effect Host) -> a .
--   onHost k = handle Host.tool argv -> ... in { k Unit }.
--
-- Handlers bind lexically, so the callee's handler is handed to the callback
-- as leading arguments: each use of `k` in the callee becomes `k R` where R
-- is a record of `perform`s made in the callee's scope (and `get C` for a
-- coeffect), and each argument passed in that position becomes
-- `fn h -> handle Host.op x -> h.op x | ... in { arg }`, which re-handles the
-- effect by forwarding to the record. The signature gains the record type.
-- Resuming effects only: an exiting handler cannot be forwarded this way.
handledParams :: [STop] -> M.Map Name (M.Map Int ([Name], [Name]))
handledParams tops =
  M.filter (not . M.null) $
    M.fromListWith (M.unionWith (\(a, b) (c, d) -> (nub (a ++ c), nub (b ++ d))))
      [ (fn, M.fromListWith (\(a, b) (c, d) -> (nub (a ++ c), nub (b ++ d))) entries)
        | TSig fn _ pres <- tops,
          S.member fn defined,
          let ownC = [c | Just ("$coeffect", SVar c) <- pres]
              ownE = [e | Just ("$effect", SVar e) <- pres]
              entries =
                [ (fromInteger i, ([c], []))
                  | Just ("$paramCoeffect", STup [SInt i, SVar c]) <- pres, c `notElem` ownC, M.member c coeffMap ]
                  ++ [ (fromInteger i, ([], [e]))
                       | Just ("$paramEffect", STup [SInt i, SVar e]) <- pres, e `notElem` ownE, not (builtinEffect e), M.member e effMap ]
      ]
  where
    defined = S.fromList [n | TBind n _ _ _ <- tops]
    coeffMap = declaredCoeffects tops
    effMap = declaredEffects tops

desugarHandledParams :: [STop] -> [STop]
desugarHandledParams tops = desugarHandledParamsWith (handledParams tops) (declaredCoeffects tops) (declaredEffects tops) tops

-- With whole-program tables, for lowering one unit at a time.
desugarHandledParamsWith :: M.Map Name (M.Map Int ([Name], [Name])) -> M.Map Name Ty -> M.Map Name [(Name, Ty)] -> [STop] -> [STop]
desugarHandledParamsWith handled coeffMap effMap tops
  | M.null handled = tops
  | otherwise = map top tops
  where
    ordered (cs, es) = (sort cs, sort es)
    capsAt fn i = ordered <$> (M.lookup fn handled >>= M.lookup i)

    top = \case
      TSig fn (as, r) pres
        | Just ps <- M.lookup fn handled ->
            let as' = [maybe t (\caps -> extend caps t) (ordered <$> M.lookup i ps) | (i, t) <- zip [0 :: Int ..] as]
                keep = \case
                  Just ("$paramCoeffect", STup [SInt i, SVar c]) | Just (cs, _) <- M.lookup (fromInteger i) ps, c `elem` cs -> False
                  Just ("$paramEffect", STup [SInt i, SVar e]) | Just (_, es) <- M.lookup (fromInteger i) ps, e `elem` es -> False
                  _ -> True
             in TSig fn (as', r) (filter keep pres)
      TBind fn ps gs body ->
        let uses = case M.lookup fn handled of
              Nothing -> M.empty
              Just hp -> M.fromList [(v, ordered caps) | (i, PVar v) <- zip [0 :: Int ..] ps, Just caps <- [M.lookup i hp]]
            ex = rewrite uses
         in TBind fn ps (map (mapGuardE ex) gs) (ex body)
      TEval e -> TEval (rewrite M.empty e)
      t -> t

    extend (cs, es) t =
      foldr TArrT t ([M.findWithDefault TOther c coeffMap | c <- cs] ++ [recTy e | e <- es])
    recTy e = TRecT [(op, t) | (op, t) <- M.findWithDefault [] e effMap] Nothing

    -- uses of a handled parameter get the handler; arguments passed to a
    -- handled position get wrapped
    rewrite uses = transformEP step id S.empty
      where
        step bs e = case e of
          SVar v | Just caps <- M.lookup v uses, S.notMember v bs -> foldl' SApp e (handlerArgs caps)
          SApp f arg
            | (SVar callee, args) <- spine e,
              S.notMember callee bs,
              Just caps <- capsAt callee (length args - 1) ->
                SApp f (wrapArg caps arg)
          _ -> e
        spine = \case
          SMark _ x -> spine x
          SApp f x -> let (h, xs) = spine f in (h, xs ++ [x])
          x -> (x, [])

    handlerArgs (cs, es) = [SGet c | c <- cs] ++ [handlerRecord e | e <- es]
    handlerRecord e =
      SRec
        [ (op, SLam xs (SPerform False e op (map SVar xs)))
          | (op, t) <- M.findWithDefault [] e effMap,
            let xs = ["$hp.x" ++ show k | k <- [1 .. max 1 (tyArity t)]]
        ]
    wrapArg (cs, es) arg =
      let cNames = ["$hp.c" ++ show k | (k, _) <- zip [0 :: Int ..] cs]
          eNames = ["$hp.e" ++ show k | (k, _) <- zip [0 :: Int ..] es]
          withEs = foldr (\(e, h) body -> SHandle (forwardArms e h) body) arg (zip es eNames)
          withCs = foldr (\(c, h) body -> SWith False (SVar h) c body) withEs (zip cs cNames)
       in SLam (cNames ++ eNames) withCs
    forwardArms e h =
      [ SHandlerArm e op (map PVar xs) (foldl' SApp (SProj (SVar h) [op]) (map SVar xs))
        | (op, t) <- M.findWithDefault [] e effMap,
          let xs = ["$hp.a" ++ show k | k <- [1 .. max 1 (tyArity t)]]
      ]

--------------------------------------------------------------------------------
-- `get` of something that is not a coeffect is a call
--------------------------------------------------------------------------------

-- The parser reads `get K` as a coeffect read. When K is not a declared
-- coeffect and a function named `get` is in scope (a top-level definition or
-- a local), it is that function applied to K, as before the effects work
-- (review bug 12).
restoreGetCalls :: [STop] -> [STop]
restoreGetCalls tops = map top tops
  where
    coeffs = S.fromList [n | TCoeffect n _ <- tops]
    fixE = transformEP (\bs e -> case e of
      SGet k | S.notMember k coeffs, S.member "get" bs || topGet -> SApp (SVar "get") (SVar k)
      _ -> e) id
    topGet = not (null [() | TBind "get" _ _ _ <- tops])
    top = \case
      TBind n ps gs b ->
        let bs = S.fromList (concatMap patVars ps)
         in TBind n ps (map (mapGuardE (fixE bs)) gs) (fixE bs b)
      TEval e -> TEval (fixE S.empty e)
      t -> t

--------------------------------------------------------------------------------
-- A stage is a publication boundary only as its statement's one stage
--------------------------------------------------------------------------------

-- In Sol a `>` statement is one transaction, and its stage journal records
-- the statement. Two stages in one statement share its transaction, so a
-- failure in the later one rolled back the earlier one's writes (review bug
-- 8). A statement (and a native definition) may hold one stage.
stageErrors :: [STop] -> [Diagnostic]
stageErrors tops = concatMap top tops
  where
    top = \case
      TBind fn _ gs b -> check fn (concat [stages g | GBool g <- gs] ++ concat [stages g | GPat _ g <- gs] ++ stages b)
      TEval e -> check "<statement>" (stages e)
      _ -> []
    check fn ls
      | length ls > 1 =
          [ inDefinition fn (diagnostic EffectError Nothing
              ("one statement holds " ++ show (length ls) ++ " stages (" ++ intercalate ", " ls
                 ++ "): a stage commits with its statement, so a later stage's failure would undo an earlier one; put each stage in its own `>` statement"))
          ]
      | otherwise = []
    stages e = [lbl l | SStage l _ <- universe e]
    lbl = \case
      SMark _ x -> lbl x
      SStrI [SegStr t] -> show t
      _ -> "a stage"
    universe e = e : concatMap universe (children e)
    children = \case
      SMark _ x -> [x]
      SApp a b -> [a, b]
      SLam _ b -> [b]
      SDelay a -> [a]
      SForce a -> [a]
      SBlock ss x -> concatMap stmtE ss ++ [x]
      SCase x arms -> x : map snd arms
      SBin _ a b -> [a, b]
      SUnary _ a -> [a]
      SProj x _ -> [x]
      SRec fs -> map snd fs
      SUpd m as -> m : map snd as
      STup es -> es
      SList es -> es
      SStrI segs -> [x | SegExpr x <- segs]
      SWith _ p _ b -> [p, b]
      SPerform _ _ _ as -> as
      SHandle arms b -> b : map shBody arms
      SExit x -> [x]
      SStage l b -> [l, b]
      _ -> []
    stmtE = \case
      SBind _ _ x -> [x]
      SBindPat _ x -> [x]
      SUnit x -> [x]

--------------------------------------------------------------------------------
-- A managed resource is not returned out of its scope
--------------------------------------------------------------------------------

-- `with managed p as C in { body }` releases C when the body ends. A function
-- value the body returns that reads C (a lambda that `get`s it, or a named
-- function whose contract requires it) would read it after the release
-- (review bug 5). Refused where the body's result is such a value: through
-- blocks, branches, and tuples, records and lists built in result position.
-- A value stored elsewhere and called later is not caught by this rule.
managedEscapeErrors :: M.Map Name EffectContract -> [STop] -> [Diagnostic]
managedEscapeErrors contracts tops = concat [walkTop fn b | TBind fn _ _ b <- tops] ++ concat [walkTop "<eval>" e | TEval e <- tops]
  where
    walkTop fn = go
      where
        go e = case e of
          SWith True p c b -> go p ++ escapes c b ++ go b
          _ -> concatMap go (children e)
        escapes c b = [ inDefinition fn (diagnostic EffectError Nothing
                          ("the managed coeffect '" ++ displayName c ++ "' is released when its `with` ends, but the `with` returns "
                             ++ what ++ " that reads it: read it inside the `with` and return the result instead"))
                      | what <- results c b ]
    results c = \case
      SMark _ x -> results c x
      SBlock _ x -> results c x
      SCase _ arms -> concatMap (results c . snd) arms
      STup es -> concatMap (results c) es
      SList es -> concatMap (results c) es
      SRec fs -> concatMap (results c . snd) fs
      SLam _ body | reads c body -> ["a function"]
      SDelay body | reads c body -> ["a delayed computation"]
      SVar f | Just k <- M.lookup f contracts, S.member c (ecCoeffects k) -> ["'" ++ displayName f ++ "'"]
      _ -> []
    reads c = \case
      SGet c' -> c' == c
      SVar f -> maybe False (S.member c . ecCoeffects) (M.lookup f contracts)
      e -> any (reads c) (children e)
    children = \case
      SMark _ x -> [x]
      SApp a b -> [a, b]
      SLam _ b -> [b]
      SDelay a -> [a]
      SForce a -> [a]
      SBlock ss x -> concatMap stmtE ss ++ [x]
      SCase x arms -> x : map snd arms
      SBin _ a b -> [a, b]
      SUnary _ a -> [a]
      SProj x _ -> [x]
      SRec fs -> map snd fs
      SUpd m as -> m : map snd as
      STup es -> es
      SList es -> es
      SStrI segs -> [x | SegExpr x <- segs]
      SWith _ p _ b -> [p, b]
      SPerform _ _ _ as -> as
      SHandle arms b -> b : map shBody arms
      SExit x -> [x]
      SStage l b -> [l, b]
      _ -> []
    stmtE = \case
      SBind _ _ x -> [x]
      SBindPat _ x -> [x]
      SUnit x -> [x]

--------------------------------------------------------------------------------
-- Capabilities: coeffects whose value is a permission token
--------------------------------------------------------------------------------

-- The capability types (Sol.Cap; docs/2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md §4).
capabilityTypes :: S.Set Name
capabilityTypes = S.fromList ["Cap.Root", "Cap.Serial", "Cap.Net", "Cap.Proc", "Cap.Fs"]

-- the constructors the preamble declares those types with: never written
capabilityConstructors :: S.Set Name
capabilityConstructors = S.fromList ["CapRootToken", "CapSerialToken", "CapNetToken", "CapProcToken", "CapFsToken"]

isCapabilityType :: Ty -> Bool
isCapabilityType = \case
  TCon n [] -> S.member n capabilityTypes
  _ -> False

mentionsCapability :: Ty -> Bool
mentionsCapability = \case
  TCon n as -> S.member n capabilityTypes || any mentionsCapability as
  TTup ts -> any mentionsCapability ts
  TArrT a b -> mentionsCapability a || mentionsCapability b
  TVApp _ as -> any mentionsCapability as
  TRecT fs _ -> any (mentionsCapability . snd) fs
  _ -> False

-- A coeffect is a capability when its type is a capability type: there is
-- no separate keyword (docs/2026-12-04-EFFECT-DECLARATION-SYNTAX.md §2).
capabilityCoeffects :: [STop] -> S.Set Name
capabilityCoeffects tops = S.fromList [c | TCoeffect c t <- tops, isCapabilityType t]

-- The rules that keep a capability a permission handed down, not a value
-- kept (§3.2, §3.3 of the amendment):
--  * a token is not written: its constructors are the runtime's;
--  * `Cap.root` is read only by a top-level statement (or `main`), so every
--    function gets its authority from its caller or from a coeffect;
--  * a capability type is not stored: not a field of a declared type, not
--    inside another type in a coeffect, and not a function's result (the
--    `Cap.*` derivations are the only functions that return one);
--  * the `with` that provides a capability coeffect does not return a
--    function that reads it.
-- Not caught: a closure that captured a token and is stored or sent
-- somewhere other than the `with`'s result.
capabilityErrors :: M.Map Name EffectContract -> [STop] -> [Diagnostic]
capabilityErrors contracts tops = forged ++ rootUses ++ stored ++ escapes
  where
    caps = capabilityCoeffects tops
    bodies = [(fn, b) | TBind fn _ _ b <- tops] ++ [("<statement>", e) | TEval e <- tops]
    say owner msg = inDefinition owner (diagnostic EffectError Nothing msg)
    forged =
      [ say fn ("'" ++ c ++ "' builds a capability by hand: a capability comes only from `Cap.root` and the `Cap.*` derivations")
        | (fn, b) <- bodies, SVar c <- universe b, S.member c capabilityConstructors ]
    rootUses =
      [ say fn ("'" ++ displayName fn ++ "' reads `Cap.root`: only a top-level statement holds the run's root capability; take the capability as an argument, or require it with a capability coeffect")
        | TBind fn _ _ b <- tops, fn /= "main", any isRoot (universe b) ]
    isRoot = \case SVar "Cap.root" -> True; _ -> False
    stored =
      [ aboutDefinition n (diagnostic EffectError Nothing
          ("type '" ++ displayName n ++ "' has a capability field: a capability is passed as an argument or provided as a coeffect, not stored"))
        | TType n _ _ cons <- tops, S.notMember n capabilityTypes, any (any mentionsCapability . snd) cons ]
      ++ [ aboutDefinition c (diagnostic EffectError Nothing
             ("coeffect '" ++ displayName c ++ "' holds a capability inside another type: a capability coeffect's type is the capability type itself"))
           | TCoeffect c t <- tops, mentionsCapability t, not (isCapabilityType t) ]
      ++ [ say fn ("'" ++ displayName fn ++ "' returns a capability: only the `Cap.*` derivations do; provide the capability with `with` where it is derived")
           | TSig fn (_, r) _ <- tops, not ("Cap." `isPrefixOf` fn), not ("$" `isPrefixOf` fn), mentionsCapability (resultOf r) ]
    resultOf = \case TArrT _ b -> resultOf b; t -> t
    escapes =
      [ say fn ("the capability '" ++ displayName c ++ "' is provided for this `with` only, but the `with` returns " ++ what ++ " that reads it")
        | (fn, b0) <- bodies, SWith _ _ c b <- universe b0, S.member c caps, what <- results c b ]
    results c = \case
      SMark _ x -> results c x
      SBlock _ x -> results c x
      SCase _ arms -> concatMap (results c . snd) arms
      STup es -> concatMap (results c) es
      SList es -> concatMap (results c) es
      SRec fs -> concatMap (results c . snd) fs
      SLam _ body | any (reads c) (universe body) -> ["a function"]
      SDelay body | any (reads c) (universe body) -> ["a delayed computation"]
      SVar f | Just k <- M.lookup f contracts, S.member c (ecCoeffects k) -> ["'" ++ displayName f ++ "'"]
      SGet g | g == c -> ["the capability itself"]
      _ -> []
    reads c = \case
      SGet g -> g == c
      SVar f | Just k <- M.lookup f contracts -> S.member c (ecCoeffects k)
      _ -> False

-- The capabilities section of `sol --requirements` (amendment §3.4): the
-- capability coeffects the script declares, what it derives from the root
-- (with the path, host or executable where that is written out), and the
-- primitives it still calls without a capability. `tokenFree` pairs each
-- such primitive with the one that takes a token; `withFeature` is whether
-- the file has the `capabilities` feature (the last list is its work list).
formatCapabilityReport :: [(Name, Name)] -> Bool -> [STop] -> String
formatCapabilityReport tokenFree withFeature tops
  | null declared && null derived && null free = ""
  | otherwise = unlines (["", "Capabilities:"] ++ section "declared" declared ++ section "derived from the root" derived ++ freeLines)
  where
    bodies = [(displayName fn, b) | TBind fn _ _ b <- tops, not ("$" `isPrefixOf` fn)] ++ zip ["statement " ++ show i | i <- [1 :: Int ..]] [e | TEval e <- tops]
    section title rows = if null rows then [] else ("  " ++ title ++ ":") : map ("    " ++) rows
    declared = [displayName c ++ " : " ++ renderTy t | TCoeffect c t <- tops, isCapabilityType t]
    derived = nub
      [ kind ++ " " ++ target ++ "  (" ++ owner ++ ")"
        | (owner, b) <- bodies, SApp (SApp (SVar d) _) arg <- map unmark (universe b),
          Just kind <- [lookup d derivations],
          let target = case unmark arg of SStrI [SegStr t] -> t; _ -> "(computed)" ]
    derivations = [("Cap.serial", "serial"), ("Cap.net", "net"), ("Cap.proc", "process"), ("Cap.fs", "files")]
    free = nub [(prim, with, owner) | (owner, b) <- bodies, SVar prim <- universe b, Just with <- [lookup prim tokenFree]]
    freeLines
      | null free = []
      | withFeature = "  without a capability (each acts on anything; the form that takes a capability is named):" : ["    " ++ prim ++ "  in " ++ owner ++ "  -> " ++ with | (prim, with, owner) <- free]
      | otherwise = ["  capabilities are off for this file (`-capabilities`): " ++ show (length free) ++ " call(s) act without one"]
    unmark = \case SMark _ x -> unmark x; x -> x

--------------------------------------------------------------------------------
-- Mutation classes (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, section 12)
--------------------------------------------------------------------------------

className :: MutClass -> String
className = \case
  MTxn -> "txn"
  MDeferred -> "deferred"
  MObserve -> "observe"
  MCompensable _ -> "compensable"
  MIrreversible -> "irreversible"

-- acts on the world when it is called, outside the statement's transaction
happensNow :: MutClass -> Bool
happensNow = \case
  MTxn -> False
  MDeferred -> False
  _ -> True

-- The classes of Sol's primitives. Reads through the transaction
-- (`readPath`, `exists`, `ls`) and console output (`print`) have no class:
-- any operation may be implemented with them. A capability token form has
-- the class of the operation it guards. The names with a class that happens
-- now are the statement rule's list (Sol.Main.Statements).
solPrimitiveClasses :: M.Map Name MutClass
solPrimitiveClasses =
  M.fromList $
    [(n, MTxn) | n <- ["writePath", "write", "writeAll", "mkdirp", "rm", "rmdir", "moveText", "mv", "logTo"]]
      ++ [ (n, MDeferred)
           | n <- [ "Defer.run", "sh", "shq", "shStatus", "Try.sh", "Proc.later", "Proc.afterCommit", "NativeGit.afterCommit",
                    "NativeGit.pushLater", "NativeGit.headLater", "NativeGit.tagAt", "NativeArchive.afterCommit" ]
         ]
      ++ [ (n, MObserve)
           | n <- [ "readNow", "readLineNow", "Now", "NowLine", "IO.readLine", "Stream.stdin", "Stream.openRead",
                    "Stream.readChunk", "Stream.readLine", "Stream.readCsv", "Sha256.stream", "Serial.read",
                    "Serial.expect", "Child.read", "Child.expect", "Child.wait",
                    "Env.get", "Env.switch", "Sys.uptimeMs", "Proc.queryWith", "Proc.query", "Proc.queryReplayable",
                    "NativeGit.query", "Http.get", "Http.head" ]
         ]
      ++ [(n, MCompensable "restore") | n <- ["Env.set", "Env.unset", "NativeGit.commitNow", "Fs.copyNew", "Fs.renameNew", "Proc.runUndoable"]]
      ++ [ (n, MIrreversible)
           | n <- [ "writeNow", "appendNow", "shNow", "NowSet", "NowAdd", "NowSh", "Fs.copyNow", "Fs.copyPublishNow",
                    "Fs.removeNow", "Fs.renameNow", "Stream.openWrite", "Stream.writeChunk", "Http.request", "Http.download",
                    "Proc.runNow", "Proc.streamNow", "Proc.inheritNow", "Proc.pipeline", "Proc.start",
                    "NativeGit.push", "Serial.open", "Serial.write", "Serial.close", "Child.open", "Child.write",
                    "Child.kill", "Serial.openWith", "Proc.runWith", "Proc.streamWith", "Proc.inheritWith",
                    "Http.requestWith", "Http.downloadWith", "Fs.copyWith", "Fs.removeWith", "Fs.renameWith" ]
         ]

-- The labels of Sol's primitives (direct-calls intent, section 3): every
-- name in Sol's impure, immediate and capability-token lists and in the
-- class table above has a row, and EffectsCheck group 52 fails when one is
-- added without. `IO` alone is a primitive no label describes: what `read`
-- and `write` touch is decided by their argument, and a stream may be a
-- file, the terminal or a socket. `Defer.run` has none of its own: it
-- causes what the work it is given does. The capability token forms carry
-- the labels of the operation they guard, for the reports; no contract has
-- to declare them (they are not in the impure set).
solPrimitiveLabels :: M.Map Name (S.Set Name)
solPrimitiveLabels =
  M.fromList $
    [(n, S.fromList ls) | (ls, ns) <- rows, n <- ns]
  where
    rows =
      [ ( ["IO.Proc"],
          [ "sh", "shq", "shStatus", "shNow", "Try.sh", "NowSh", "Proc.runNow", "Proc.streamNow", "Proc.inheritNow",
            "Proc.pipeline", "Proc.start", "Proc.later", "Proc.afterCommit", "Proc.query", "Proc.queryWith",
            "Proc.queryReplayable", "Proc.runUndoable", "Proc.runWith", "Proc.streamWith", "Proc.inheritWith",
            "Child.open", "Child.write", "Child.read", "Child.expect", "Child.wait", "Child.kill" ] ),
        ( ["IO.Fs"],
          [ "open", "readAll", "writeAll", "close", "Try.readPath", "fileRead", "fileReadIfPresent", "fileWrite",
            "fileAppend", "fileExists", "Try.ls", "Try.stat", "Try.exists", "Try.lstat", "Try.statKind", "Try.walk",
            "Try.tempDir", "Try.tempFile", "logTo", "readPath", "readPathOr", "writePath", "mkdirp", "rm", "rmdir",
            "moveText", "mv", "ls", "stat", "exists", "isDir", "isLink", "tempDir", "tempFile", "Fs.tempDir",
            "Host.snapshot", "readNow", "writeNow", "appendNow", "Now", "NowSet", "NowAdd", "Fs.copyNew",
            "Fs.renameNew", "Fs.copyNow", "Fs.copyPublishNow", "Fs.removeNow", "Fs.renameNow", "Fs.copyWith",
            "Fs.removeWith", "Fs.renameWith", "Stream.openRead", "Stream.openWrite", "Sys.mtime",
            "NativeGit.afterCommit", "NativeGit.query", "NativeGit.headLater", "NativeGit.tagAt",
            "NativeGit.commitNow", "NativeArchive.afterCommit" ] ),
        (["IO.Fs", "IO.Net"], ["NativeGit.push", "NativeGit.pushLater", "Http.download", "Http.downloadWith"]),
        (["IO.Net"], ["Http.request", "Http.requestWith", "Http.get", "Http.head", "View.serve", "View.liveApp"]),
        ( ["IO.Env"],
          [ "Env.get", "Env.all", "Env.set", "Env.unset", "Env.switch", "Sys.env", "Sys.args", "Sys.name", "args",
            "Script.args", "Script.name", "Fs.cwd", "Fs.home" ] ),
        (["IO.Clock"], ["timeNow", "sleepMs", "Sys.uptimeMs", "Sys.timeUs", "Sys.sleepUs"]),
        ( ["IO.Console"],
          [ "print", "log", "input", "IO.print", "IO.eprint", "IO.readAll", "IO.readLine", "Sys.readLine", "Sys.stderr",
            "readLineNow", "NowLine", "Stream.stdin" ] ),
        ( ["IO.Serial"],
          ["Serial.open", "Serial.openWith", "Serial.write", "Serial.read", "Serial.expect", "Serial.close"] ),
        ( [ioEffect],
          [ "read", "write", "use", "run", "fuelPreempts", "Script.exit", "Plan.record", "Plan.openTrace",
            "Plan.noteTrace", "Plan.finishTrace", "Stream.readChunk", "Stream.readLine", "Stream.readCsv",
            "Stream.writeChunk", "Sha256.stream" ] ),
        ([], ["Defer.run"])
      ]

-- `Defer.run label work` does not run `work` where it stands: the work lands
-- after the statement commits, as immediate work. So what `work` reaches is
-- not something the statement, or a handler, reaches. This drops it.
withoutDeferredWork :: SExpr -> SExpr
withoutDeferredWork = transformEP (const cut) id S.empty
  where
    cut e = case e of
      SApp f _ | SApp g _ <- unmark f, SVar "Defer.run" <- unmark g -> f
      _ -> e

-- the classes an effect's operations declare; an operation that declares
-- none is irreversible
declaredClasses :: [STop] -> M.Map (Name, Name) MutClass
declaredClasses tops = M.fromList [((e, op), c) | TOpClass e cs <- tops, (op, c) <- cs]

-- May an operation declared `want` be implemented by code of class `got`?
-- (the table of section 12.2; code with no class is always allowed)
mayImplement :: MutClass -> MutClass -> Bool
mayImplement want got = case (want, got) of
  (MIrreversible, _) -> True
  (MCompensable _, MIrreversible) -> False
  (MCompensable _, _) -> True
  (MObserve, MObserve) -> True
  (MObserve, _) -> False
  (MDeferred, MTxn) -> True
  (MDeferred, MDeferred) -> True
  (MDeferred, _) -> False
  (MTxn, MTxn) -> True
  (MTxn, _) -> False

allowedFor :: MutClass -> String
allowedFor = \case
  MTxn -> "pure or txn code"
  MDeferred -> "pure, txn or deferred code"
  MObserve -> "pure or observe code (nothing that writes)"
  MCompensable _ -> "anything but irreversible code"
  MIrreversible -> "any code"

-- What an expression reaches that has a class: classified primitives, and
-- the effect operations it performs (whose class is the declared one), by
-- following top-level references. Each is paired with the name to show.
-- `withPerforms` is False for a statement: every operation it performs is
-- handled inside it, so what it reaches is what the handlers reach.
classesReached :: Bool -> (Name -> Maybe MutClass) -> [STop] -> SExpr -> [(String, MutClass)]
classesReached withPerforms primClass tops e00 = nub (go S.empty (sFree e0) (performs e0))
  where
    e0 = withoutDeferredWork e00
    declared = declaredClasses tops
    -- A formal parameter such as List.map's f must not lead traversal
    -- into an unrelated top-level function named f in the caller.
    bodies = M.map (map withoutDeferredWork) $ M.fromListWith (++) $
      [(n, map (SLam (concatMap patVars ps)) (b : guardExprs gs)) | TBind n ps gs b <- tops]
        ++ [(n ++ "." ++ m, [b]) | TStruct n _ fs <- tops, (m, b) <- fs]
    guardExprs gs = [g | GBool g <- gs] ++ [g | GPat _ g <- gs]
    performs e = if not withPerforms then [] else [(displayName eff ++ "." ++ op, M.findWithDefault MIrreversible (eff, op) declared) | SPerform _ eff op _ <- universe e]
    go _ [] acc = acc
    go seen (n : rest) acc
      | S.member n seen = go seen rest acc
      | Just c <- primClass n = go (S.insert n seen) rest ((displayName n, c) : acc)
      | Just bs <- M.lookup n bodies = go (S.insert n seen) (concatMap sFree bs ++ rest) (concatMap performs bs ++ acc)
      | otherwise = go (S.insert n seen) rest acc

mutationErrors :: (Name -> Maybe MutClass) -> [STop] -> [Diagnostic]
mutationErrors primClass tops = declErrs ++ handlerErrs ++ assertedErrs
  where
    effects = M.fromList [(n, ops) | TEffect n ops <- tops]
    declared = declaredClasses tops
    resultOf = \case TArrT _ r -> resultOf r; t -> t
    firstArg = \case TArrT a _ -> Just a; _ -> Nothing
    opErr e op msg = aboutDefinition e (diagnostic EffectError Nothing ("operation '" ++ displayName e ++ "." ++ op ++ "' " ++ msg))
    declErrs =
      concat
        [ case c of
            MDeferred -> case resultOf t of
              TCon "Deferred" [_] -> []
              r -> [opErr e op ("is declared deferred but returns '" ++ renderTy r ++ "': a deferred operation lands after the statement commits, so it returns `Deferred a`")]
            MCompensable undo -> case lookup undo ops of
              Nothing -> [opErr e op ("is compensable by '" ++ undo ++ "', which is not an operation of '" ++ displayName e ++ "'")]
              Just ut
                | undo == op -> [opErr e op "names itself as its own inverse"]
                | Just (MCompensable _) <- M.lookup (e, undo) declared -> [opErr e op ("is compensable by '" ++ undo ++ "', which is itself compensable: an inverse is not undone")]
                | fmap renderTy (firstArg ut) /= fmap renderTy (firstArg t) || renderTy (resultOf ut) /= "Unit" || arity ut /= 1 ->
                    [opErr e op ("is compensable by '" ++ undo ++ " : " ++ renderTy ut ++ "': the inverse takes the operation's first argument and returns Unit")]
                | otherwise -> []
            _ -> []
          | TOpClass e cs <- tops, Just ops <- [M.lookup e effects], (op, c) <- cs, Just t <- [lookup op ops]
        ]
    arity = \case TArrT _ r -> 1 + arity r; _ -> 0 :: Int
    handlerErrs =
      [ inDefinition owner (diagnostic EffectError Nothing
          ("the handler of '" ++ displayName (shEffect arm) ++ "." ++ shOp arm ++ "' reaches " ++ intercalate ", " [n ++ " (" ++ className c ++ ")" | (n, c) <- bad]
             ++ ": the operation is declared " ++ className want ++ ", which may be implemented by " ++ allowedFor want))
        | (owner, body) <- owners, SHandle arms _ <- universe body, arm <- arms,
          let want = M.findWithDefault MIrreversible (shEffect arm, shOp arm) declared,
          want /= MIrreversible,
          let bound = concatMap patVars (shPats arm),
          let bad = [r | r@(_, c) <- classesReached True primClass tops (SLam bound (shBody arm)), not (mayImplement want c)],
          not (null bad)
      ]
    guardExprs gs = [g | GBool g <- gs] ++ [g | GPat _ g <- gs]
    owners =
      [(fn, e) | TBind fn _ gs b <- tops, e <- b : guardExprs gs]
        ++ [(n ++ "." ++ m, b) | TStruct n _ fs <- tops, (m, b) <- fs]
        ++ [("<statement>", e) | TEval e <- tops]
    ownersByName = M.toList (M.fromListWith (++) [(o, [e]) | (o, e) <- owners])
    -- An inverse the author asserts and nothing checks is a claim stronger
    -- than the code proves (amendment section 7, point 2): its use sits in a
    -- function marked `unsafe`, or in a file that starts `unsafe program.`
    unsafeSigs = S.fromList [n | TSig n _ pres <- tops, any (\p -> (fst <$> p) == Just "$unsafe") pres]
    assertedErrs =
      [ inDefinition owner (diagnostic EffectError Nothing
          ("uses " ++ prim ++ ", whose inverse is asserted and not checked: " ++ fix))
        | not (S.member "$module" unsafeSigs),
          prim <- assertedInverse, primClass prim /= Nothing,
          (owner, exprs) <- ownersByName, not (S.member owner unsafeSigs),
          any (\body -> prim `elem` [v | SVar v <- universe body]) exprs,
          let fix = if owner == "<statement>"
                then "call it from a function marked `unsafe`, or start the file with `unsafe program.`"
                else "mark '" ++ displayName owner ++ "' `unsafe` in its signature, or start the file with `unsafe program.`"
      ]

-- primitives that are compensable only on the author's word
assertedInverse :: [Name]
assertedInverse = ["Proc.runUndoable"]

-- The mutations section of `sol --requirements`, `--effects` and `--plan`:
-- the classes the script's effects declare, and for each statement what it
-- reaches, by class.
formatMutationReport :: (Name -> Maybe MutClass) -> [STop] -> [STop] -> [(String, SExpr)] -> String
formatMutationReport primClass userTops tops entries
  | null declLines && null stmtLines = ""
  | otherwise = unlines (["", "Mutations:"] ++ declLines ++ stmtLines)
  where
    effects = [(e, ops) | TEffect e ops <- userTops, not ("$" `isPrefixOf` e)]
    declared = declaredClasses userTops
    declLines =
      [ "  " ++ displayName e ++ "." ++ op ++ " : " ++ shown c
        | (e, ops) <- effects, any (\(op, _) -> M.member (e, op) declared) ops, (op, _) <- ops,
          let c = M.findWithDefault MIrreversible (e, op) declared ]
    shown = \case MCompensable undo -> "compensable (" ++ undo ++ ")"; c -> className c
    order = ["irreversible", "compensable", "observe", "deferred", "txn"]
    stmtLines =
      concat
        [ ("  " ++ label ++ ":") : rows
          | (label, e) <- entries,
            let reached = classesReached False primClass tops e,
            let rows = [ "    " ++ k ++ ": " ++ intercalate ", " (sort ns) | k <- order, let ns = [n | (n, c) <- reached, className c == k], not (null ns) ],
            not (null rows)
        ]

-- an expression and every expression inside it
universe :: SExpr -> [SExpr]
universe e = e : concatMap universe (kids e)
  where
    kids = \case
      SMark _ x -> [x]
      SLam _ b -> [b]
      SDelay a -> [a]
      SForce a -> [a]
      SApp f a -> [f, a]
      SBlock ss x -> concatMap stmtE ss ++ [x]
      SCase x arms -> x : map snd arms
      SBin _ a b -> [a, b]
      SUnary _ a -> [a]
      SProj x _ -> [x]
      SRec fs -> map snd fs
      SUpd m as -> m : map snd as
      STup es -> es
      SList es -> es
      SStrI segs -> [x | SegExpr x <- segs]
      SWith _ p _ b -> [p, b]
      SPerform _ _ _ as -> as
      SHandle arms b -> b : map shBody arms
      SExit x -> [x]
      SStage l b -> [l, b]
      _ -> []
    stmtE = \case
      SBind _ _ x -> [x]
      SBindPat _ x -> [x]
      SUnit x -> [x]

--------------------------------------------------------------------------------
-- A coeffect is read-only context: not a linear value
--------------------------------------------------------------------------------

-- A coeffect is a hidden argument any number of callees may read, and a
-- requiring function need not read it at all; a linear value must be used
-- exactly once, so a linear coeffect failed with an error naming `$ce.0`
-- (review bug 9). A resource is owned by whoever uses it (a managed
-- provider, or an argument), not shared as context. What holds a linear value
-- (a list of them, a type with one in a field) is linear with it.
linearCoeffectErrors :: [STop] -> [Diagnostic]
linearCoeffectErrors tops =
  [ aboutDefinition c (diagnostic EffectError Nothing
      ("coeffect '" ++ displayName c ++ "' has the linear type '" ++ renderTy t
         ++ "': a coeffect is read-only context that any callee may read, so it cannot hold a value that must be used exactly once"))
    | TCoeffect c t <- tops, isLin (shapeOfTyIn (owners tops) (shapeTyTable tops) t)
  ]

--------------------------------------------------------------------------------
-- `exit` cannot leave a function value
--------------------------------------------------------------------------------

-- An exiting handler (one whose arm uses `exit`) turns every `perform` of its
-- effect into a call that may return early. That lowering reaches a function
-- body and a callback passed where a higher-order function has an `$exit`
-- twin; any other lambda is lowered as an ordinary function value, so an
-- `exit` raised inside it was lost and the computation resumed
-- (docs/2026-12-03-EFFECTS-IMPLEMENTATION-REVIEW.md, bug 1). Until `exit` is
-- lowered per handler site, such a lambda is refused: a `perform` of an
-- exiting effect, or a call to a function whose contract names one, inside
-- a lambda that does not handle that effect itself.
lambdaExitErrors :: M.Map Name EffectContract -> M.Map Name HofEffectSig -> [STop] -> [Diagnostic]
lambdaExitErrors contracts hofMap tops
  | S.null exiting = []
  | otherwise = concat [topErrs fn ps gs b | TBind fn ps gs b <- tops] ++ concat [walk "<eval>" False S.empty S.empty e | TEval e <- tops]
  where
    exiting = collectExitingEffects contracts tops
    exitParams :: M.Map Name (S.Set Int)
    exitParams =
      M.fromList
        [ (fn, ps)
          | (fn, h) <- M.toList hofMap,
            let varPs = M.keysSet (M.filter (not . S.null) (hofParamEffectVars h)),
            let concPs = M.keysSet (M.filter (not . S.null . S.intersection exiting) (hofParamEffects h)),
            let ps = varPs `S.union` concPs,
            not (S.null ps)
        ]
    appSpine e = let walkApp acc x = case x of SApp a b -> walkApp (b : acc) a; SMark _ y -> walkApp acc y; _ -> (x, acc) in walkApp [] e
    exitingOf f = maybe S.empty (S.intersection exiting . S.fromList . orderedEffects) (M.lookup f contracts)
    topErrs fn ps gs b =
      let bound = S.fromList (concatMap patVars ps)
       in concat [walk fn False S.empty bound g | GBool g <- gs] ++ concat [walk fn False S.empty bound g | GPat _ g <- gs] ++ walk fn False S.empty bound b
    refuse fn what eff =
      [ inDefinition fn (diagnostic EffectError Nothing
          ("'" ++ displayName what ++ "' inside a lambda can exit through a handler of '" ++ displayName eff
             ++ "', and exit cannot leave a function value: handle '" ++ displayName eff
             ++ "' inside the lambda, make it a named function, or pass it to an effectful traversal (std/effect)"))
      ]
    refuseExit fn =
      [ inDefinition fn (diagnostic EffectError Nothing
          "'exit' inside a lambda or a local function would leave only that function: write it in the handler arm itself, or give a value back and exit there")
      ]
    -- inLam: inside a lambda or a local function, lowered as an ordinary
    -- function value; handled: the effects handled inside it, and `ownArm`
    -- where the handler arm an `exit` belongs to is inside it too
    ownArm = "exit#"
    walk :: Name -> Bool -> S.Set Name -> S.Set Name -> SExpr -> [Diagnostic]
    walk fn inLam handled bound expr = case expr of
      SMark _ e -> go e
      SPerform _ eff op as ->
        (if inLam && S.member eff exiting && S.notMember eff handled then refuse fn (eff ++ "." ++ op) eff else [])
          ++ concatMap go as
      SHandle arms b ->
        let handled' = if inLam then S.union handled (S.fromList (map shEffect arms)) else handled
         in walk fn inLam handled' bound b ++ concat [walk fn inLam (S.insert ownArm handled) (S.union bound (S.fromList (concatMap patVars (shPats a)))) (shBody a) | a <- arms]
      SLam ps b -> walk fn True S.empty (S.union bound (S.fromList ps)) b
      SDelay b -> walk fn True S.empty bound b
      SForce a -> go a
      SApp _ _
        | (SVar f, args) <- appSpine expr, S.notMember f bound, Just effPs <- M.lookup f exitParams ->
            concat [ case (S.member i effPs, a) of
                       (True, SLam ps b) -> walk fn False S.empty (S.union bound (S.fromList ps)) b
                       (True, SMark _ (SLam ps b)) -> walk fn False S.empty (S.union bound (S.fromList ps)) b
                       _ -> go a
                   | (i, a) <- zip [0 :: Int ..] args ]
              ++ callErr f
      SApp a b -> go a ++ go b
      SVar v | inLam, S.notMember v bound, not (S.null (exitingOf v)) -> nameErr v
      SWith _ p n b -> go p ++ walk fn inLam handled (S.insert n bound) b
      SExit e -> (if inLam && S.notMember ownArm handled then refuseExit fn else []) ++ go e
      SStage l b -> go l ++ go b
      SBlock ss e ->
        let (errs, bound') = foldl' stmt ([], bound) ss
         in errs ++ walk fn inLam handled bound' e
      SCase x arms -> go x ++ concat [walk fn inLam handled (S.union bound (S.fromList (patVars p))) e | (p, e) <- arms]
      SBin _ a b -> go a ++ go b
      SUnary _ a -> go a
      SProj e _ -> go e
      SRec fs -> concatMap (go . snd) fs
      SUpd m as -> go m ++ concatMap (go . snd) as
      STup es -> concatMap go es
      SList es -> concatMap go es
      SStrI segs -> concat [go e | SegExpr e <- segs]
      _ -> []
      where
        go = walk fn inLam handled bound
        unhandled f = S.toList (exitingOf f `S.difference` handled)
        nameErr v = concat [refuse fn v e | e <- take 1 (unhandled v)]
        callErr f = if inLam then nameErr f else []
        stmt (errs, b) st = case st of
          SBind n ps e
            -- the arms or clauses after a guard are part of the body
            | null ps || isFallthrough n -> (errs ++ walk fn inLam handled (bindingScope b n ps e) e, S.insert n b)
            | otherwise -> (errs ++ walk fn True S.empty (bindingScope b n ps e) e, S.insert n b)
          SBindPat p e -> (errs ++ walk fn inLam handled b e, S.union b (S.fromList (patVars p)))
          SUnit e -> (errs ++ walk fn inLam handled b e, b)

--------------------------------------------------------------------------------
-- Which effects can end the computation that performs them
--------------------------------------------------------------------------------

-- An effect exits when some handler's arm for it uses `exit`, and also when the
-- arm performs an effect that exits, itself or in a function it calls: in
--   handle Quit.quit d -> exit d in { handle Ask.ask v -> perform Quit.quit v in { .. } }
-- `perform Ask.ask 1` may leave both handlers. Only the arm's own effect counts
-- (review bug 7: a resuming effect handled beside an exiting one was marked
-- exiting too), over every handler of the program.
collectExitingEffects :: M.Map Name EffectContract -> [STop] -> S.Set Name
collectExitingEffects contracts tops = grow (S.fromList [eff | (eff, True, _) <- arms])
  where
    grow known = if S.isSubsetOf more known then known else grow (S.union known more)
      where more = S.fromList [eff | (eff, _, performed) <- arms, not (S.null (S.intersection known performed))]
    arms = concat [concatMap handlers (b : map guardExpr gs) | TBind _ _ gs b <- tops] ++ concat [handlers e | TEval e <- tops]
    guardExpr = \case GBool e -> e; GPat _ e -> e
    handlers = \case
      SHandle as b -> [(shEffect a, exprHasExit (shBody a), outward (S.fromList (concatMap patVars (shPats a))) (shBody a)) | a <- as]
        ++ concatMap (handlers . shBody) as ++ handlers b
      e -> ofParts (const handlers) S.empty e
    -- the effects an expression performs and does not handle itself; a function
    -- it names counts as called
    outward bound = \case
      SPerform _ eff _ as -> S.insert eff (foldMap (outward bound) as)
      SHandle as b -> (outward bound b `S.difference` S.fromList (map shEffect as))
        <> mconcat [outward (S.union bound (S.fromList (concatMap patVars (shPats a)))) (shBody a) | a <- as]
      SVar f | S.notMember f bound -> maybe S.empty ecEffects (M.lookup f contracts)
      e -> ofParts outward bound e
    ofParts :: Monoid m => (S.Set Name -> SExpr -> m) -> S.Set Name -> SExpr -> m
    ofParts f bound = getConst . scopedChildren (\scope e -> Const (f scope e)) id bound

-- Does an expression contain `SExit` belonging to the IMMEDIATELY enclosing
-- handler (i.e. not inside a nested `SHandle` arm)?
exprHasExit :: SExpr -> Bool
exprHasExit = \case
  SMark _ e -> exprHasExit e
  SExit _ -> True
  SStage l b -> exprHasExit l || exprHasExit b
  SHandle _ b -> exprHasExit b
  SWith _ p _ b -> exprHasExit p || exprHasExit b
  SPerform _ _ _ as -> any exprHasExit as
  SApp a b -> exprHasExit a || exprHasExit b
  SLam _ e -> exprHasExit e
  SDelay e -> exprHasExit e
  SForce e -> exprHasExit e
  SBlock ss e -> any stmtHasExit ss || exprHasExit e
  SCase x arms -> exprHasExit x || any (exprHasExit . snd) arms
  SBin _ a b -> exprHasExit a || exprHasExit b
  SUnary _ a -> exprHasExit a
  SProj e _ -> exprHasExit e
  SRec fs -> any (exprHasExit . snd) fs
  SUpd m as -> exprHasExit m || any (exprHasExit . snd) as
  STup es -> any exprHasExit es
  SList es -> any exprHasExit es
  SStrI segs -> any (\case SegExpr e -> exprHasExit e; _ -> False) segs
  _ -> False
  where
    stmtHasExit = \case
      SBind _ _ e -> exprHasExit e
      SBindPat _ e -> exprHasExit e
      SUnit e -> exprHasExit e

--------------------------------------------------------------------------------
-- Milestones 2 & 3: Hidden context-argument & handler-record lowering
--------------------------------------------------------------------------------

coeffectCheckName :: Name -> Name
coeffectCheckName c = "$ce_check." ++ c

orderedCoeffects :: EffectContract -> [Name]
orderedCoeffects = sort . S.toList . ecCoeffects

orderedEffects :: EffectContract -> [Name]
orderedEffects = sort . S.toList . ecEffects

wrapReturnResult :: Name -> Ty -> Ty
wrapReturnResult exVar (TArrT a b) = TArrT a (wrapReturnResult exVar b)
wrapReturnResult exVar ret = TCon "Result" [ret, TVarT exVar]

-- Lower `SGet`, `SWith`, `SPerform`, `SHandle`, and `SExit` into ordinary
-- FP-RISC syntax (hidden coeffect arguments + typed handler records + tagged
-- `Result` unwinding for exiting effects).
lowerEffects :: EffectResult -> Bool -> [STop] -> [STop]
lowerEffects = lowerEffectsTraced False

lowerCoeffects :: EffectResult -> Bool -> [STop] -> [STop]
lowerCoeffects = lowerEffectsTraced False

isSensitiveName :: Name -> Bool
isSensitiveName n =
  let low = map toLower n
   in any (`isInfixOf` low) ["secret", "token", "password", "passwd", "apikey", "api_key", "cred", "private", "auth"]

lowerEffectsTraced :: Bool -> EffectResult -> Bool -> [STop] -> [STop]
lowerEffectsTraced tracing res emitHelpers tops0 =
  let tops = restoreGetCalls (desugarHandledParamsWith (effectHandledParams res) (effectDeclaredCoeffects res) (effectDeclaredEffects res) tops0)
      ctx = buildLowerCtx tracing res emitHelpers tops
   in evalState (concat <$> mapM (lowerTop ctx) tops) 0

-- The raw I/O a report shows for a function: what its contract declares
-- (`IO`, or its labels), or for one without a contract what was inferred.
-- Labels come first and `IO` last: beside labels it says that something no
-- label describes is reached as well.
rawIOOf :: EffectResult -> Name -> [Name]
rawIOOf res fn =
  let found = case M.lookup fn (effectContractsMap res) of
        Just c | not (S.member fn (effectInferred res)) -> if ecIO c then S.singleton ioEffect else ecIOLabels c
        _ -> M.findWithDefault S.empty fn (effectIOLabels res)
   in S.toList (S.delete ioEffect found) ++ [ioEffect | S.member ioEffect found]

--------------------------------------------------------------------------------
-- Startup requirements report (`sol --requirements`)
--------------------------------------------------------------------------------

-- Scope a script report to the coeffects, effects, and functions actually
-- declared or referenced in `tops` (the script's own top-level items), so
-- unused declarations from imported libraries do not clutter the output.
scriptReportScope :: EffectResult -> [STop] -> (S.Set Name, S.Set Name, S.Set Name)
scriptReportScope res tops = (usedCoeffs, usedEffs, userFns)
  where
    contracts = effectContractsMap res
    hofs = effectHofMap res
    declCoeffs = S.fromList [c | TCoeffect c _ <- tops]
    declEffs = S.fromList [e | TEffect e _ <- tops]
    userFns =
      S.fromList
        ( [fn | TSig fn _ _ <- tops]
            ++ [fn | TBind fn _ _ _ <- tops]
        )
    allSites =
      concat
        ( [clauseSites ps gs b | TBind _ ps gs b <- tops]
            ++ [exprSites False S.empty S.empty S.empty e | TEval e <- tops]
        )
    siteCoeffs = S.unions (map siteC allSites)
    siteEffs = S.unions (map siteE allSites)
    siteC = \case
      SiteGet _ c -> S.singleton c
      SiteWith c -> S.singleton c
      SiteRef _ _ f -> maybe S.empty ecCoeffects (M.lookup f contracts)
      _ -> S.empty
    siteE = \case
      SitePerform _ _ _ e _ _ -> S.singleton e
      SiteHandle arms -> S.fromList [e | (e, _, _) <- arms]
      SiteRef _ _ f -> maybe S.empty ecEffects (M.lookup f contracts)
      _ -> S.empty
    sigCoeffs =
      S.unions
        [ maybe S.empty ecCoeffects (M.lookup fn contracts)
            `S.union` maybe S.empty (S.unions . M.elems . hofParamCoeffects) (M.lookup fn hofs)
          | fn <- S.toList userFns
        ]
    sigEffs =
      S.unions
        [ maybe S.empty ecEffects (M.lookup fn contracts)
            `S.union` maybe S.empty (S.unions . M.elems . hofParamEffects) (M.lookup fn hofs)
          | fn <- S.toList userFns
        ]
    usedCoeffs = S.unions [declCoeffs, siteCoeffs, sigCoeffs]
    usedEffs = S.unions [declEffs, siteEffs, sigEffs]

-- Sol supplies its numbered execution entries. Follow helper bodies as well
-- as contracts so that operations discharged inside a helper remain visible.
formatBlockRequirements :: EffectResult -> [STop] -> [(String, SExpr)] -> String
formatBlockRequirements _ _ [] = ""
formatBlockRequirements res tops0 entries0 = unlines ("Named requirements by execution block:" : map render entries)
  where
    -- A function that handles its callback's effects (the onHost pattern)
    -- is seen as `sol --check` sees it: after the handled-param rewrite each
    -- argument at a handled position sits inside its own `with`/`handle`, so
    -- what the function handles is not reported as needed from outside.
    desugar = desugarHandledParamsWith (effectHandledParams res) (effectDeclaredCoeffects res) (effectDeclaredEffects res)
    tops = desugar tops0
    entries = zip (map fst entries0) [e | TEval e <- desugar [TEval e | (_, e) <- entries0]]
    bodies = M.fromListWith (++) [(n, clauseSites ps gs e) | TBind n ps gs e <- tops]
    names xs = if S.null xs then "none" else intercalate ", " (map displayName (S.toAscList xs))
    render (label, body) =
      let sites = exprSites False S.empty S.empty S.empty body
          (cs, es, openC, openE) = walk S.empty mempty [(S.empty, S.empty, site) | site <- sites]
          external = ["coeffects " ++ names openC | not (S.null openC)]
                  ++ ["effects " ++ names openE | not (S.null openE)]
       in "  " ++ label ++ "  coeffects: " ++ names cs ++ "  effects: " ++ names es
            ++ (if null external then "" else "  needs from outside: " ++ intercalate "; " external)
    walk _ acc [] = acc
    walk seen acc ((pc, he, site):rest) =
      let add cs es supplied handled = acc <> (cs, es, cs S.\\ supplied, es S.\\ handled)
          next extra = walk seen extra rest
       in case site of
            SiteGet local c -> next (add (S.singleton c) S.empty (pc <> local) he)
            SitePerform _ _ local e _ _ -> next (add S.empty (S.singleton e) pc (he <> local))
            SiteWith c -> next (acc <> (S.singleton c, mempty, mempty, mempty))
            SiteHandle arms -> next (acc <> (mempty, S.fromList [e | (e,_,_) <- arms], mempty, mempty))
            SiteRef localC localE fn ->
              let supplied = pc <> localC
                  handled = he <> localE
                  key = (fn, supplied, handled)
                  acc' = case M.lookup fn (effectContractsMap res) of
                    Just c -> add (ecCoeffects c) (ecEffects c) supplied handled
                    Nothing -> acc
               in if S.member key seen then next acc' else
                    walk (S.insert key seen) acc'
                      ([(supplied, handled, s) | s <- M.findWithDefault [] fn bodies] ++ rest)
            _ -> next acc

formatRequirementsReport :: FilePath -> EffectResult -> [STop] -> String
formatRequirementsReport path res tops =
  unlines $
    ["Requirements for " ++ path ++ ":"]
      ++ coeffSection
      ++ effSection
      ++ stageSection
      ++ contractSection
      ++ statusSection
  where
    (usedCoeffs, usedEffs, userFns) = scriptReportScope res tops
    coeffs = [(n, ty) | (n, ty) <- M.toList (effectDeclaredCoeffects res), S.member n usedCoeffs]
    effs = [(n, ops) | (n, ops) <- M.toList (effectDeclaredEffects res), S.member n usedEffs]
    contracts = [(fn, c) | (fn, c) <- M.toList (effectContractsMap res), S.member fn userFns]
    stagesAtTop = concatMap topStages tops
    stageSection =
      if null stagesAtTop
        then []
        else "  Stages:" : ["    - " ++ s | s <- stagesAtTop]
    providedAtTop =
      nub
        [ (c, managed)
          | t <- tops,
            (c, managed) <- topProvides t
        ]
    handledAtTop =
      S.fromList
        [ ef
          | t <- tops,
            ef <- topHandles t
        ]
    coeffSection =
      if null coeffs
        then ["  Coeffects: (none)"]
        else
          "  Coeffects:"
            : [ "    - "
                  ++ displayName n
                  ++ " : "
                  ++ renderTy ty
                  ++ case lookup n providedAtTop of
                    Just True -> "  [provided: managed]"
                    Just False -> "  [provided: immutable]"
                    Nothing -> ""
                | (n, ty) <- coeffs
              ]
    effSection =
      if null effs
        then ["  Effects: (none)"]
        else
          "  Effects:"
            : [ "    - "
                  ++ displayName n
                  ++ " { "
                  ++ intercalate ", " [op ++ " : " ++ renderTy t | (op, t) <- ops]
                  ++ " }"
                  ++ (if S.member n handledAtTop then "  [handled]" else "")
                | (n, ops) <- effs
              ]
    hofs = M.filterWithKey (\fn _ -> S.member fn userFns) (effectHofMap res)
    labelled = M.filterWithKey (\fn _ -> S.member fn userFns) (effectIOLabels res)
    contractNames = sort (nub (map fst contracts ++ M.keys hofs ++ M.keys labelled))
    contractSection =
      if null contractNames
        then []
        else
          "  Checked functions:"
            : [ "    - " ++ displayName fn ++ renderContract fn (M.lookup fn (effectContractsMap res)) (M.lookup fn hofs)
                  ++ (if S.member fn (effectInferred res) || M.member fn labelled then "  (inferred)" else "")
                | fn <- contractNames
              ]
    renderContract fn mC mH =
      let isP = maybe False ecPure mC
          cs = maybe [] (map displayName . sort . S.toList . ecCoeffects) mC ++ maybe [] (sort . S.toList . hofCoeffectVars) mH
          es = maybe [] (map displayName . sort . S.toList . ecEffects) mC ++ maybe [] (sort . S.toList . hofEffectVars) mH
                 ++ rawIOOf res fn
       in if isP
            then (if maybe False ecTrusted mC then " | trusted pure" else " | pure")
            else
              (if null cs then "" else " | coeffect " ++ intercalate ", " cs)
                ++ (if null es then "" else " | effect " ++ intercalate ", " es)
    statusSection =
      case effectDiagnostics res of
        [] -> ["Static check: OK"]
        ds -> "Static check: FAILED" : ["  * " ++ diagnosticBody d | d <- ds]

    topProvides = \case
      TBind _ _ gs b -> concatMap guardProvides gs ++ exprProvides b
      TEval e -> exprProvides e
      _ -> []
    guardProvides = \case
      GBool e -> exprProvides e
      GPat _ e -> exprProvides e
    exprProvides = \case
      SMark _ e -> exprProvides e
      SWith m p c b -> (c, m) : exprProvides p ++ exprProvides b
      SHandle arms b -> concatMap (exprProvides . shBody) arms ++ exprProvides b
      SPerform _ _ _ as -> concatMap exprProvides as
      SExit e -> exprProvides e
      SStage l b -> exprProvides l ++ exprProvides b
      SApp a b -> exprProvides a ++ exprProvides b
      SLam _ e -> exprProvides e
      SDelay e -> exprProvides e
      SForce e -> exprProvides e
      SBlock ss e -> concatMap stmtProvides ss ++ exprProvides e
      SCase x arms -> exprProvides x ++ concatMap (exprProvides . snd) arms
      SBin _ a b -> exprProvides a ++ exprProvides b
      SUnary _ a -> exprProvides a
      SProj e _ -> exprProvides e
      SRec fs -> concatMap (exprProvides . snd) fs
      SUpd m as -> exprProvides m ++ concatMap (exprProvides . snd) as
      STup es -> concatMap exprProvides es
      SList es -> concatMap exprProvides es
      SStrI segs -> concat [exprProvides e | SegExpr e <- segs]
      _ -> []
    stmtProvides = \case
      SBind _ _ e -> exprProvides e
      SBindPat _ e -> exprProvides e
      SUnit e -> exprProvides e

    topHandles = \case
      TBind _ _ gs b -> concatMap guardHandles gs ++ exprHandles b
      TEval e -> exprHandles e
      _ -> []
    guardHandles = \case
      GBool e -> exprHandles e
      GPat _ e -> exprHandles e
    exprHandles = \case
      SMark _ e -> exprHandles e
      SHandle arms b -> map shEffect arms ++ concatMap (exprHandles . shBody) arms ++ exprHandles b
      SWith _ p _ b -> exprHandles p ++ exprHandles b
      SPerform _ _ _ as -> concatMap exprHandles as
      SExit e -> exprHandles e
      SStage l b -> exprHandles l ++ exprHandles b
      SApp a b -> exprHandles a ++ exprHandles b
      SLam _ e -> exprHandles e
      SDelay e -> exprHandles e
      SForce e -> exprHandles e
      SBlock ss e -> concatMap stmtHandles ss ++ exprHandles e
      SCase x arms -> exprHandles x ++ concatMap (exprHandles . snd) arms
      SBin _ a b -> exprHandles a ++ exprHandles b
      SUnary _ a -> exprHandles a
      SProj e _ -> exprHandles e
      SRec fs -> concatMap (exprHandles . snd) fs
      SUpd m as -> exprHandles m ++ concatMap (exprHandles . snd) as
      STup es -> concatMap exprHandles es
      SList es -> concatMap exprHandles es
      SStrI segs -> concat [exprHandles e | SegExpr e <- segs]
      _ -> []
    stmtHandles = \case
      SBind _ _ e -> exprHandles e
      SBindPat _ e -> exprHandles e
      SUnit e -> exprHandles e

    topStages = \case
      TBind _ _ gs b -> concatMap guardStages gs ++ exprStages b
      TEval e -> exprStages e
      _ -> []
    guardStages = \case
      GBool e -> exprStages e
      GPat _ e -> exprStages e
    stageLabel = \case
      SMark _ e -> stageLabel e
      SStrI [SegStr s] -> s
      _ -> "<dynamic>"
    exprStages = \case
      SMark _ e -> exprStages e
      SStage l b -> stageLabel l : exprStages l ++ exprStages b
      SWith _ p _ b -> exprStages p ++ exprStages b
      SHandle arms b -> concatMap (exprStages . shBody) arms ++ exprStages b
      SPerform _ _ _ as -> concatMap exprStages as
      SExit e -> exprStages e
      SApp a b -> exprStages a ++ exprStages b
      SLam _ e -> exprStages e
      SDelay e -> exprStages e
      SForce e -> exprStages e
      SBlock ss e -> concatMap stmtStages ss ++ exprStages e
      SCase x arms -> exprStages x ++ concatMap (exprStages . snd) arms
      SBin _ a b -> exprStages a ++ exprStages b
      SUnary _ a -> exprStages a
      SProj e _ -> exprStages e
      SRec fs -> concatMap (exprStages . snd) fs
      SUpd m as -> exprStages m ++ concatMap (exprStages . snd) as
      STup es -> concatMap exprStages es
      SList es -> concatMap exprStages es
      SStrI segs -> concat [exprStages e | SegExpr e <- segs]
      _ -> []
    stmtStages = \case
      SBind _ _ e -> exprStages e
      SBindPat _ e -> exprStages e
      SUnit e -> exprStages e

--------------------------------------------------------------------------------
-- Effect summary (`sol --effects`) and execution plan (`sol --plan`)
--------------------------------------------------------------------------------

formatEffectsReport :: FilePath -> EffectResult -> [STop] -> String
formatEffectsReport path res tops =
  unlines $
    ["Effects for " ++ path ++ ":"]
      ++ effSection
      ++ fnSection
      ++ statusSection
  where
    (_, usedEffs, userFns) = scriptReportScope res tops
    effs = [(n, ops) | (n, ops) <- M.toList (effectDeclaredEffects res), S.member n usedEffs]
    exiting = effectExitingEffects res
    handledAtTop = S.fromList (concatMap topHandles tops)
    effSection =
      if null effs
        then ["  Declared effects: (none)"]
        else
          "  Declared effects:"
            : [ "    - "
                  ++ displayName n
                  ++ " { "
                  ++ intercalate ", " [op ++ " : " ++ renderTy t | (op, t) <- ops]
                  ++ " }"
                  ++ (if S.member n handledAtTop then "  [handled]" else "")
                  ++ (if S.member n exiting then "  [exiting]" else "")
                | (n, ops) <- effs
              ]
    contracts = M.filterWithKey (\fn _ -> S.member fn userFns) (effectContractsMap res)
    hofs = M.filterWithKey (\fn _ -> S.member fn userFns) (effectHofMap res)
    effFns =
      sort
        [ fn
          | fn <- nub (M.keys contracts ++ M.keys hofs ++ M.keys labelled),
            let cs = maybe S.empty ecEffects (M.lookup fn contracts),
            let vs = maybe S.empty hofEffectVars (M.lookup fn hofs),
            let ps = maybe M.empty hofParamEffects (M.lookup fn hofs),
            let io = not (null (rawIOOf res fn)),
            io || not (S.null cs) || not (S.null vs) || not (M.null ps)
        ]
    fnSection =
      if null effFns
        then ["  Effectful functions: (none)"]
        else
          "  Effectful functions:"
            : [ "    - " ++ displayName fn ++ " | effect " ++ intercalate ", " (effList fn)
                  ++ (if S.member fn (effectInferred res) || M.member fn labelled then "  (inferred)" else "")
                | fn <- effFns
              ]
    labelled = M.filterWithKey (\fn _ -> S.member fn userFns) (effectIOLabels res)
    effList fn =
      let cs = maybe [] (map displayName . sort . S.toList . ecEffects) (M.lookup fn contracts)
          vs = maybe [] (sort . S.toList . hofEffectVars) (M.lookup fn hofs)
       in cs ++ vs ++ rawIOOf res fn
    statusSection =
      case effectDiagnostics res of
        [] -> ["Static check: OK"]
        ds -> "Static check: FAILED" : ["  * " ++ diagnosticBody d | d <- ds]
    topHandles = \case
      TBind _ _ gs b -> concatMap guardHandles gs ++ exprHandles b
      TEval e -> exprHandles e
      _ -> []
    guardHandles = \case
      GBool e -> exprHandles e
      GPat _ e -> exprHandles e
    exprHandles = \case
      SMark _ e -> exprHandles e
      SHandle arms b -> map shEffect arms ++ concatMap (exprHandles . shBody) arms ++ exprHandles b
      SWith _ p _ b -> exprHandles p ++ exprHandles b
      SPerform _ _ _ as -> concatMap exprHandles as
      SExit e -> exprHandles e
      SStage l b -> exprHandles l ++ exprHandles b
      SApp a b -> exprHandles a ++ exprHandles b
      SLam _ e -> exprHandles e
      SDelay e -> exprHandles e
      SForce e -> exprHandles e
      SBlock ss e -> concatMap stmtHandles ss ++ exprHandles e
      SCase x arms -> exprHandles x ++ concatMap (exprHandles . snd) arms
      SBin _ a b -> exprHandles a ++ exprHandles b
      SUnary _ a -> exprHandles a
      SProj e _ -> exprHandles e
      SRec fs -> concatMap (exprHandles . snd) fs
      SUpd m as -> exprHandles m ++ concatMap (exprHandles . snd) as
      STup es -> concatMap exprHandles es
      SList es -> concatMap exprHandles es
      SStrI segs -> concat [exprHandles e | SegExpr e <- segs]
      _ -> []
    stmtHandles = \case
      SBind _ _ e -> exprHandles e
      SBindPat _ e -> exprHandles e
      SUnit e -> exprHandles e

data PlanNode
  = PlanStep String [PlanNode]
  | PlanLeaf String
  deriving (Eq, Show)

formatPlanReport :: FilePath -> [(Bool, SExpr)] -> EffectResult -> [STop] -> String
formatPlanReport path blocks res tops =
  unlines $
    ["Execution plan for " ++ path ++ ":"]
      ++ entryLines
      ++ statusSection
  where
    fnBodies :: M.Map Name [SExpr]
    fnBodies = M.fromListWith (++) [(fn, [b]) | TBind fn _ _ b <- tops]
    evalEntries = zip [1 :: Int ..] blocks
    hasMain = any (\case TBind "main" [] _ _ -> True; _ -> False) tops
    entryNodes
      | not (null evalEntries) =
          [ let modeTag = if isImm then "[immediate >!]" else "[transactional >]"
                kids = planExpr S.empty body
             in PlanStep ("Statement " ++ show i ++ " " ++ modeTag) (if null kids then [PlanLeaf "(pure / no stages or effects)"] else kids)
            | (i, (isImm, body)) <- evalEntries
          ]
      | hasMain =
          let kids = concatMap (planExpr S.empty) (M.findWithDefault [] "main" fnBodies)
           in [PlanStep "Entry main [transactional]" (if null kids then [PlanLeaf "(pure / no stages or effects)"] else kids)]
      | otherwise = [PlanLeaf "(no top-level statements or main)"]
    entryLines = concatMap (renderNode "  ") entryNodes
    renderNode indent = \case
      PlanLeaf s -> [indent ++ "- " ++ s]
      PlanStep s kids -> (indent ++ "- " ++ s) : concatMap (renderNode (indent ++ "  ")) kids
    stageLabel = \case
      SMark _ e -> stageLabel e
      SStrI [SegStr s] -> s
      _ -> "<dynamic>"
    planExpr :: S.Set Name -> SExpr -> [PlanNode]
    planExpr seen = \case
      SMark _ e -> planExpr seen e
      SStage l b ->
        [PlanStep ("Stage: " ++ stageLabel l) (planExpr seen l ++ planExpr seen b)]
      SWith managed p c b ->
        let kind = if managed then "managed" else "immutable"
         in [PlanStep ("Provide [" ++ kind ++ "]: " ++ displayName c) (planExpr seen p ++ planExpr seen b)]
      SHandle arms b ->
        let effNames = intercalate ", " (map displayName (nub (map shEffect arms)))
            armNodes = concatMap (planExpr seen . shBody) arms
            bodyNodes = planExpr seen b
         in [PlanStep ("Handle: " ++ effNames) (bodyNodes ++ armNodes)]
      SPerform isFwd eff op args ->
        let verb = if isFwd then "Forward" else "Perform"
         in concatMap (planExpr seen) args ++ [PlanLeaf (verb ++ ": " ++ displayName eff ++ "." ++ op)]
      SExit e -> planExpr seen e ++ [PlanLeaf "Exit handler"]
      SVar fn
        | S.notMember fn seen, Just bs <- M.lookup fn fnBodies ->
            concatMap (planExpr (S.insert fn seen)) bs
      SApp a b -> planExpr seen a ++ planExpr seen b
      SLam _ b -> planExpr seen b
      SDelay b -> planExpr seen b
      SForce b -> planExpr seen b
      SBlock ss fin -> concatMap (planStmt seen) ss ++ planExpr seen fin
      SCase x arms ->
        let scrutNodes = planExpr seen x
            armNodes = [planExpr seen e | (_, e) <- arms]
            interesting = any (not . null) armNodes
         in scrutNodes
              ++ [ PlanStep
                     ("Conditional (" ++ show (length arms) ++ " branches)")
                     [PlanStep ("Branch " ++ show idx) ns | (idx, ns) <- zip [1 :: Int ..] armNodes, not (null ns)]
                   | interesting
                 ]
      SBin _ a b -> planExpr seen a ++ planExpr seen b
      SUnary _ a -> planExpr seen a
      SProj e _ -> planExpr seen e
      SRec fs -> concatMap (planExpr seen . snd) fs
      SUpd m as -> planExpr seen m ++ concatMap (planExpr seen . snd) as
      STup es -> concatMap (planExpr seen) es
      SList es -> concatMap (planExpr seen) es
      SStrI segs -> concat [planExpr seen e | SegExpr e <- segs]
      _ -> []
    planStmt seen = \case
      SBind _ _ e -> planExpr seen e
      SBindPat _ e -> planExpr seen e
      SUnit e -> planExpr seen e
    statusSection =
      case effectDiagnostics res of
        [] -> ["Static check: OK"]
        ds -> "Static check: FAILED" : ["  * " ++ diagnosticBody d | d <- ds]

renderTy :: Ty -> String
renderTy = \case
  TCon n [] -> writtenName (displayName n)
  TCon n ts -> writtenName (displayName n) ++ " " ++ unwords (map renderAtom ts)
  TVarT v -> v
  TTup ts -> "(" ++ intercalate ", " (map renderTy ts) ++ ")"
  TArrT a b -> renderAtom a ++ " -> " ++ renderTy b
  TVApp v ts -> v ++ " " ++ unwords (map renderAtom ts)
  TRecT fs tl ->
    "{ "
      ++ intercalate ", " [f ++ " : " ++ renderTy t | (f, t) <- fs]
      ++ maybe "" (" | " ++) tl
      ++ " }"
  TOther -> "_"
  where
    renderAtom t@(TArrT _ _) = "(" ++ renderTy t ++ ")"
    renderAtom t@(TCon _ (_ : _)) = "(" ++ renderTy t ++ ")"
    renderAtom t = renderTy t

--------------------------------------------------------------------------------
-- Helpers & scope-aware site extraction
--------------------------------------------------------------------------------

duplicates :: Ord a => [a] -> [a]
duplicates xs =
  sort [x | (x, n) <- M.toList (M.fromListWith (+) [(a, 1 :: Int) | a <- xs]), n > 1]

-- a name as its module writes it, for messages, traces and the printed plan
displayName :: Name -> String
displayName = unhashed

-- For site collection only: a block-local name bound to a lambda, a local
-- function, a named function or a partial application is replaced by its
-- definition where it is used, so a callback passed by a local name is
-- judged by what it is (`marker = fn x -> ...; L.parMap marker xs`).
-- Recursive locals are left alone, and an entry is dropped under a binder
-- that would capture one of its names.
inlineLocalCallbacks :: SExpr -> SExpr
inlineLocalCallbacks = go M.empty
  where
    go env e = case e of
      SVar v | Just r <- M.lookup v env -> r
      SVar _ -> e
      SMark o x -> SMark o (go env x)
      SApp a b -> SApp (go env a) (go env b)
      SLam ps b -> SLam ps (go (hide ps env) b)
      SDelay b -> SDelay (go env b)
      SForce b -> SForce (go env b)
      SBlock ss fin -> let (ss', env') = stmts env ss in SBlock ss' (go env' fin)
      SCase x alts -> SCase (go env x) [(p, go (hide (patVars p) env) a) | (p, a) <- alts]
      SBin op a b -> SBin op (go env a) (go env b)
      SUnary op a -> SUnary op (go env a)
      SProj x path -> SProj (go env x) path
      SRec fs -> SRec [(n, go env x) | (n, x) <- fs]
      SUpd m as -> SUpd (go env m) [(p, go env x) | (p, x) <- as]
      STup es -> STup (map (go env) es)
      SList es -> SList (map (go env) es)
      SStrI segs -> SStrI [case sg of SegExpr x -> SegExpr (go env x); o -> o | sg <- segs]
      SWith m p c b -> SWith m (go env p) c (go env b)
      SPerform fwd ef op as -> SPerform fwd ef op (map (go env) as)
      SHandle arms b ->
        SHandle [arm {shBody = go (hide (concatMap patVars (shPats arm)) env) (shBody arm)} | arm <- arms] (go env b)
      SExit x -> SExit (go env x)
      SStage l b -> SStage (go env l) (go env b)
      other -> other
    hide ns env =
      let ns' = S.fromList ns
       in M.filter (\r -> not (any (`S.member` ns') (sFree r))) (foldr M.delete env ns)
    stmts env [] = ([], env)
    stmts env (st : rest) = case st of
      SBind n ps x ->
        let x' = go (if bindsFunction ps x then hide (n : ps) env else env) x
            rhs = if null ps then x' else SLam ps x'
            env1 = hide [n] env
            env2 = if callbackish rhs && n `notElem` sFree rhs then M.insert n rhs env1 else env1
            (rest', env3) = stmts env2 rest
         in (SBind n ps x' : rest', env3)
      SBindPat p x ->
        let (rest', env') = stmts (hide (patVars p) env) rest
         in (SBindPat p (go env x) : rest', env')
      SUnit x ->
        let (rest', env') = stmts env rest
         in (SUnit (go env x) : rest', env')
    callbackish r = case unmark r of
      SLam _ _ -> True
      SVar _ -> True
      SApp _ _ -> case headOf r of SVar _ -> True; _ -> False
      _ -> False
    headOf = \case
      SMark _ x -> headOf x
      SApp f _ -> headOf f
      x -> x

clauseSites :: [SPat] -> [SGuard] -> SExpr -> [Site]
clauseSites ps gs body =
  let b0 = S.fromList (concatMap patVars ps)
      (gSites, b1) = foldl' stepGuard ([], b0) gs
   in gSites ++ exprSites False S.empty S.empty b1 body
  where
    stepGuard (acc, bs) = \case
      GBool e -> (acc ++ exprSites False S.empty S.empty bs e, bs)
      GPat p e -> (acc ++ exprSites False S.empty S.empty bs e, bs `S.union` S.fromList (patVars p))

exprSites :: Bool -> S.Set Name -> S.Set Name -> S.Set Name -> SExpr -> [Site]
exprSites inH provC handE bs = \case
  SMark _ e -> exprSites inH provC handE bs e
  SVar v -> [SiteRef provC handE v | S.notMember v bs]
  SGet c -> [SiteGet provC c]
  SWith _ p c b ->
    SiteWith c
      : exprSites inH provC handE bs p
      ++ exprSites inH (S.insert c provC) handE bs b
  SPerform isFwd eff op args ->
    SitePerform isFwd inH handE eff op (length args)
      : concatMap (exprSites inH provC handE bs) args
  SHandle arms b ->
    let armMeta = [(shEffect a, shOp a, length (shPats a)) | a <- arms]
        handled = S.fromList (map shEffect arms)
        -- Handler arm bodies run in the OUTER effect scope `handE` (current
        -- handler masked) with `inH = True` so `forward` and `exit` are allowed.
        armSites =
          concat
            [ exprSites True provC handE (bs `S.union` S.fromList (concatMap patVars (shPats a))) (shBody a)
              | a <- arms
            ]
        -- Handled body runs with `handled` added to `handE` (locally discharged).
        bodySites = exprSites inH provC (handE `S.union` handled) bs b
     in SiteHandle armMeta : armSites ++ bodySites
  SExit e -> SiteExit inH : exprSites inH provC handE bs e
  SStage l b -> exprSites inH provC handE bs l ++ exprSites inH provC handE bs b
  e0@(SApp a b) ->
    let callSite = case flattenAppSites e0 of
          (SVar callee, args) | S.notMember callee bs, not (null args) ->
            [SiteCall provC handE callee (zip [0 :: Int ..] (map (summarizeArg bs) args))]
          _ -> []
     in callSite ++ exprSites inH provC handE bs a ++ exprSites inH provC handE bs b
  SLam ps e -> exprSites inH provC handE (bs `S.union` S.fromList ps) e
  SDelay e -> exprSites inH provC handE bs e
  SForce e -> exprSites inH provC handE bs e
  SBlock ss e ->
    let (rs, bs') = stmtsSites inH provC handE bs ss
     in rs ++ exprSites inH provC handE bs' e
  SCase x arms ->
    exprSites inH provC handE bs x
      ++ concat [exprSites inH provC handE (bs `S.union` S.fromList (patVars p)) e | (p, e) <- arms]
  SBin op a b -> [SiteRef provC handE op | S.notMember op bs] ++ exprSites inH provC handE bs a ++ exprSites inH provC handE bs b
  SUnary op a -> [SiteRef provC handE op | S.notMember op bs] ++ exprSites inH provC handE bs a
  SProj e _ -> exprSites inH provC handE bs e
  SRec fs -> concatMap (exprSites inH provC handE bs . snd) fs
  SUpd m as -> exprSites inH provC handE bs m ++ concatMap (exprSites inH provC handE bs . snd) as
  STup es -> concatMap (exprSites inH provC handE bs) es
  SList es -> concatMap (exprSites inH provC handE bs) es
  SStrI segs -> concat [exprSites inH provC handE bs e | SegExpr e <- segs]
  SInt _ -> []
  where
    flattenAppSites = \case
      SMark _ x -> flattenAppSites x
      SApp f x -> let (h, xs) = flattenAppSites f in (h, xs ++ [x])
      x -> (x, [])
    summarizeArg bound = \case
      SMark _ x -> summarizeArg bound x
      SVar v | S.notMember v bound -> ArgVar v
      SVar v -> ArgLocal v
      -- the enclosing locals stay in scope: a captured parameter named like
      -- a user's top-level function is not that function (review bug 2)
      SLam ps body -> ArgLam (exprSites False S.empty S.empty (bound `S.union` S.fromList ps) body)
      x@(SApp _ _) -> case flattenAppSites x of
        (SVar v, _) | S.notMember v bound -> ArgVar v
        (SVar v, _) -> ArgLocal v
        _ -> ArgOther
      _ -> ArgOther

stmtsSites :: Bool -> S.Set Name -> S.Set Name -> S.Set Name -> [SStmt] -> ([Site], S.Set Name)
stmtsSites _ _ _ bs [] = ([], bs)
stmtsSites inH provC handE bs (SBind n ps e : rest) =
  let rs1 = exprSites inH provC handE (bindingScope bs n ps e) e
      (rs2, bs2) = stmtsSites inH provC handE (S.insert n bs) rest
   in (rs1 ++ rs2, bs2)
stmtsSites inH provC handE bs (SBindPat p e : rest) =
  let rs1 = exprSites inH provC handE bs e
      bs1 = bs `S.union` S.fromList (patVars p)
      (rs2, bs2) = stmtsSites inH provC handE bs1 rest
   in (rs1 ++ rs2, bs2)
stmtsSites inH provC handE bs (SUnit e : rest) =
  let rs1 = exprSites inH provC handE bs e
      (rs2, bs2) = stmtsSites inH provC handE bs rest
   in (rs1 ++ rs2, bs2)

-- ---- Static effect checking helpers ----------------------------------------

data CheckCtx = CheckCtx
  { ccImpurePrims :: S.Set Name,
    ccEnv :: EffectEnv,
    ccTops0 :: [STop],
    ccTops :: [STop],
    ccExitingSet :: S.Set Name,
    ccCoeffDecls :: [(Name, Ty)],
    ccEffDecls :: [(Name, [(Name, Ty)])],
    ccCoeffMap :: M.Map Name Ty,
    ccEffMap :: M.Map Name [(Name, Ty)],
    ccContracts :: M.Map Name EffectContract,
    ccHofMap :: M.Map Name HofEffectSig,
    ccSigCallbackPositions :: M.Map Name (S.Set Int),
    ccPureParams :: M.Map Name (S.Set Int),
    ccSiteMap :: M.Map Name [Site],
    ccInferredReqs :: M.Map Name (S.Set Name, S.Set Name),
    ccInferredContracts :: M.Map Name EffectContract,
    ccAllContracts :: M.Map Name EffectContract,
    ccHelperObligations :: M.Map Name (S.Set Name, S.Set Name),
    ccHandledParams :: M.Map Name (M.Map Int ([Name], [Name])),
    ccIOLabels :: M.Map Name (S.Set Name)
  }

buildCheckCtx :: S.Set Name -> EffectEnv -> [STop] -> CheckCtx
buildCheckCtx impurePrims env tops0 =
  let tops = restoreGetCalls (desugarHandledParams tops0)
      exitingSet = collectExitingEffects allContracts tops
      coeffDecls = [(n, t) | TCoeffect n t <- tops]
      effDecls = [(n, ops) | TEffect n ops <- tops]
      coeffMap = M.fromList coeffDecls
      effMap = M.fromList effDecls
      contracts = effectContracts tops
      hofMap = hofEffectSigs tops
      sigCallbackPositions =
        M.fromListWith S.union
          [ (fn, S.fromList [i | (i, TArrT _ _) <- zip [0 :: Int ..] as])
            | TSig fn (as, _) _ <- tops
          ]
      -- callback parameters declared `(a -> b | pure)` (v1.0 Q3)
      pureParams =
        M.fromListWith S.union
          [ (fn, S.fromList [fromInteger i | Just ("$paramPure", SInt i) <- pres])
            | TSig fn _ pres <- tops
          ]
      siteMap = collectSiteMap tops
      inferredReqs = inferEffectReqs contracts coeffMap effMap siteMap
      inferredContracts =
        M.fromList
          [ (fn, EffectContract cs es False True False False S.empty)
            | (fn, (cs, es)) <- M.toList inferredReqs,
              not (S.null cs && S.null es)
          ]
      allContracts = contracts `M.union` inferredContracts
      helperObligations = computeHelperObligations allContracts hofMap sigCallbackPositions siteMap
      handled = handledParams tops0
   in CheckCtx
        { ccImpurePrims = impurePrims,
          ccEnv = env,
          ccTops0 = tops0,
          ccTops = tops,
          ccExitingSet = exitingSet,
          ccCoeffDecls = coeffDecls,
          ccEffDecls = effDecls,
          ccCoeffMap = coeffMap,
          ccEffMap = effMap,
          ccContracts = contracts,
          ccHofMap = hofMap,
          ccSigCallbackPositions = sigCallbackPositions,
          ccPureParams = pureParams,
          ccSiteMap = siteMap,
          ccInferredReqs = inferredReqs,
          ccInferredContracts = inferredContracts,
          ccAllContracts = allContracts,
          ccHelperObligations = helperObligations,
          ccHandledParams = handled,
          ccIOLabels = inferIOLabels impurePrims env contracts siteMap
        }

-- The labels of a primitive: what the profile's table says, or `IO` for an
-- impure primitive the table does not have. Nothing for any other name.
primLabels :: S.Set Name -> EffectEnv -> Name -> Maybe (S.Set Name)
primLabels impurePrims env t = case envLabels env t of
  Just ls -> Just ls
  Nothing | S.member t impurePrims -> Just (S.singleton ioEffect)
  Nothing -> Nothing

-- What raw I/O a contract admits to: nothing for `| pure`, `IO` itself, or
-- its labels.
declaredIO :: EffectContract -> S.Set Name
declaredIO c
  | ecPure c = S.empty
  | ecIO c = S.singleton ioEffect
  | otherwise = ecIOLabels c

-- The labels every function without a contract may reach, by the fixed point
-- that infers named requirements: a primitive gives its own, a callee with a
-- contract what the contract declares (its own check holds it to that), and
-- any other callee what was found for it. Work handed to a primitive
-- (`Defer.run`) counts where it is written, since the function causes it.
-- This is a report, so it also follows the capability token forms, which no
-- contract has to declare (`envLabels` has them, the impure set does not).
inferIOLabels :: S.Set Name -> EffectEnv -> M.Map Name EffectContract -> M.Map Name [Site] -> M.Map Name (S.Set Name)
inferIOLabels impurePrims env contracts siteMap =
  M.filter (not . S.null) (M.map fst (leastByComponent siteTargets summary open))
  where
    open = M.filterWithKey (\fn _ -> M.notMember fn contracts) siteMap
    summary memo sites = (S.unions (map (reach memo) (siteTargets sites)), S.empty)
    reach memo t
      | Just ls <- primLabels impurePrims env t = ls
      | Just c <- M.lookup t contracts = declaredIO c
      | otherwise = maybe S.empty fst (M.lookup t memo)

-- every name a body refers to, calls, or passes on, lambdas' bodies included
siteTargets :: [Site] -> [Name]
siteTargets = concatMap $ \case
  SiteRef _ _ t -> [t]
  SiteCall _ _ t args -> t : concatMap (argTargets . snd) args
  _ -> []
  where
    argTargets = \case
      ArgVar t -> [t]
      ArgLam ss -> siteTargets ss
      _ -> []

callbackPositionsOf :: M.Map Name (S.Set Int) -> Name -> S.Set Int
callbackPositionsOf sigCallbackPositions fn =
  M.findWithDefault S.empty fn sigCallbackPositions
    `S.union` M.findWithDefault S.empty fn builtinHofCallbacks

capsOf :: M.Map Name EffectContract -> M.Map Name (S.Set Name, S.Set Name) -> Name -> (S.Set Name, S.Set Name)
capsOf contracts cur t = case M.lookup t contracts of
  Just c -> (ecCoeffects c, ecEffects c)
  Nothing -> M.findWithDefault (S.empty, S.empty) t cur

-- Proposal A: a function without a declared contract gets the
-- coeffects it reads and the effects it performs and does not handle,
-- through what it calls and the callbacks it holds: the least fixed point,
-- taken one strongly connected component at a time, callees first, so a
-- requirement climbs a chain of calls of any depth in one pass. Only a cycle
-- is iterated, and that ends by itself: the sets only grow, and hold declared
-- names only.
-- `main` and `>` statements are not inferred: what they leave unmet is
-- the error.
inferEffectReqs :: M.Map Name EffectContract -> M.Map Name Ty -> M.Map Name [(Name, Ty)] -> M.Map Name [Site] -> M.Map Name (S.Set Name, S.Set Name)
inferEffectReqs contracts coeffMap effMap siteMap =
  leastByComponent
    (\sites -> [t | SiteRef _ _ t <- sites])
    reqOf
    (M.filterWithKey (\fn _ -> M.notMember fn contracts && fn /= "main") siteMap)
  where
    reqOf cur = foldl' add (S.empty, S.empty)
      where
        add (cs, es) = \case
          SiteGet pC c | S.notMember c pC, M.member c coeffMap -> (S.insert c cs, es)
          SitePerform _ _ hE e _ _ | S.notMember e hE, M.member e effMap -> (cs, S.insert e es)
          SiteRef pC hE t ->
            let (tc, te) = capsOf contracts cur t
             in (cs `S.union` (tc `S.difference` pC), es `S.union` (te `S.difference` hE))
          _ -> (cs, es)

-- The least fixed point of `summary` over functions that refer to each
-- other, one strongly connected component at a time, the ones referred to
-- first. `summary` is given what is known so far and must be monotone in it.
-- A component that is a cycle starts from nothing and is gone round until
-- nothing changes, with no limit on the rounds: each but the last adds a name
-- to sets that are finite.
leastByComponent :: ([Site] -> [Name]) -> (M.Map Name (S.Set Name, S.Set Name) -> [Site] -> (S.Set Name, S.Set Name)) -> M.Map Name [Site] -> M.Map Name (S.Set Name, S.Set Name)
leastByComponent refs summary sitesOf = foldl' settle M.empty (stronglyConnComp graph)
  where
    graph = [(t, t, [r | r <- S.toList (S.fromList (refs ss)), M.member r sitesOf]) | (t, ss) <- M.toList sitesOf]
    learn memo t =
      let (cs, es) = summary memo (M.findWithDefault [] t sitesOf)
       in cs `seq` es `seq` M.insert t (cs, es) memo
    settle memo = \case
      AcyclicSCC t -> learn memo t
      CyclicSCC ts -> rounds (foldl' (\m t -> M.insert t (S.empty, S.empty) m) memo ts)
        where
          rounds m =
            let m' = foldl' learn m ts
             in if all (\t -> M.lookup t m' == M.lookup t m) ts then m' else rounds m'

-- the callees through which an inferred function came to require `cap`
originsOf :: CheckCtx -> Name -> Name -> [Name]
originsOf ctx fn cap =
  [ t
    | SiteRef pC hE t <- M.findWithDefault [] fn (ccSiteMap ctx),
      let (tc, te) = capsOf (ccContracts ctx) (ccInferredReqs ctx) t,
      (S.member cap tc && S.notMember cap pC) || (S.member cap te && S.notMember cap hE)
  ]

-- the path from an inferred function down to where `cap` is first required
-- (a declared contract, or the inferred function that gets/performs it).
-- The search keeps one visited set: a function searched before found no
-- path, or the search would have ended there, so each is searched once
-- and not once for every path that reaches it.
chainOf :: CheckCtx -> Name -> Name -> [Name]
chainOf ctx fn0 cap = maybe [] id (evalState (go fn0) (S.singleton fn0))
  where
    go, down :: Name -> State (S.Set Name) (Maybe [Name])
    go fn = do
      seen <- get
      let origins = originsOf ctx fn cap
          next = [t | t <- origins, S.notMember t seen]
          declared = [t | t <- next, M.notMember t (ccInferredContracts ctx)]
      case (next, declared) of
        ([], _) -> pure (if null origins then Just [] else Nothing)
        (_, t : _) -> pure (Just [t])
        _ -> firstFound (map down next)
    down t = do
      seen <- get
      if S.member t seen
        then pure Nothing
        else put (S.insert t seen) >> fmap (fmap (t :)) (go t)

-- The feature boundary: a function in a file without `effects` mentions a
-- name from a file with it, and that name needs a named effect or
-- coeffect (in its contract, declared or inferred, or on a callback
-- parameter). Mention is use. Reported once per pair, at the boundary:
-- the plain file's other functions that only call the first one are not
-- repeated.
checkFeatureBoundary :: CheckCtx -> [Diagnostic]
checkFeatureBoundary ctx =
  [ inDefinition fn (diagnostic EffectError Nothing
      ("'" ++ displayName fn ++ "' uses '" ++ displayName t ++ "', which needs " ++ why
        ++ ": this file needs the effects feature (declare `profile base, effects.`, or `profile sol, effects.` in a Sol script)"))
    | (fn, sites) <- M.toList (ccSiteMap ctx),
      envPlain (ccEnv ctx) fn,
      t <- nub [t | SiteRef _ _ t <- sites],
      not (envPlain (ccEnv ctx) t),
      Just why <- [namedNeed t]
  ]
  where
    namedNeed t =
      let c = M.lookup t (ccAllContracts ctx)
          cs = maybe [] (S.toList . ecCoeffects) c
          es = maybe [] (S.toList . ecEffects) c
          h = M.findWithDefault emptyHofSig t (ccHofMap ctx)
          named k xs = if null xs then [] else [k ++ " " ++ intercalate ", " (map displayName xs)]
       in case named "coeffect" cs ++ named "effect" es of
            []
              | hasHofInfo h || M.member t (ccHandledParams ctx) -> Just "a callback with named effects"
              | otherwise -> Nothing
            parts -> Just (intercalate " and " parts)

-- A capability is never inferred (capabilities amendment §3.1): a
-- function that reads one, or calls something that needs one, says so.
checkCapInfer :: CheckCtx -> [Diagnostic]
checkCapInfer ctx =
  let capCoeffects = capabilityCoeffects (ccTops ctx)
   in [ inDefinition fn (diagnostic EffectError Nothing
          ("'" ++ displayName fn ++ "' needs capability '" ++ displayName cap ++ "'" ++ via
            ++ " but does not declare it; add '| coeffect " ++ displayName cap ++ "' or provide it with 'with'"))
        | (fn, c) <- M.toList (ccInferredContracts ctx),
          cap <- S.toList (ecCoeffects c),
          S.member cap capCoeffects,
          let via = case chainOf ctx fn cap of
                [] -> ""
                chain -> " (via '" ++ intercalate "' via '" (map displayName chain) ++ "')"
      ]

checkLibraryContracts :: CheckCtx -> [Diagnostic]
checkLibraryContracts ctx =
  [ inDefinition fn (diagnostic EffectError Nothing
      ("'" ++ displayName fn ++ "' is in a library module and needs a declared contract: it requires "
        ++ intercalate ", " (filter (not . null) [caps "coeffect" (ecCoeffects c), caps "effect" (ecEffects c)])))
    | (fn, c) <- M.toList (ccInferredContracts ctx),
      envLibrary (ccEnv ctx) fn
  ]
  where
    caps k xs = if S.null xs then "" else k ++ " " ++ intercalate ", " (map displayName (S.toList xs))

checkEffectDecls :: CheckCtx -> [Diagnostic]
checkEffectDecls ctx = dupCoeffErrs ++ dupEffErrs ++ bothErrs ++ dupOpErrs ++ ioDeclErrs
  where
    dupCoeffErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing ("duplicate coeffect declaration '" ++ displayName n ++ "'"))
        | n <- duplicates (map fst (ccCoeffDecls ctx))
      ]
    dupEffErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing ("duplicate effect declaration '" ++ displayName n ++ "'"))
        | n <- duplicates (map fst (ccEffDecls ctx))
      ]
    bothErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing ("'" ++ displayName n ++ "' is declared as both a coeffect and an effect"))
        | n <- S.toList (S.intersection (M.keysSet (ccCoeffMap ctx)) (M.keysSet (ccEffMap ctx)))
      ]
    dupOpErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing ("effect '" ++ displayName n ++ "' declares duplicate operation '" ++ op ++ "'"))
        | (n, ops) <- ccEffDecls ctx,
          op <- duplicates (map fst ops)
      ]
    ioDeclErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing "'IO' is the built-in effect of raw I/O and cannot be declared")
        | n <- map fst (ccCoeffDecls ctx) ++ map fst (ccEffDecls ctx),
          displayName n == ioEffect
      ]

-- `| trusted pure` only where `unsafe` would be trusted (v1.0 Q3, A1)
checkTrustErrs :: CheckCtx -> [Diagnostic]
checkTrustErrs ctx =
  [ inDefinition fn (diagnostic EffectError Nothing "'| trusted pure' is allowed only in modules on the trust list; use '| pure', which is checked")
    | (fn, c) <- M.toList (ccContracts ctx),
      ecTrusted c,
      not (envTrusted (ccEnv ctx) fn)
  ]

checkEffectSig :: CheckCtx -> STop -> [Diagnostic]
checkEffectSig ctx (TSig fn _ pres) =
  let coeffs = [c | Just ("$coeffect", SVar c) <- pres]
      effs = [e | Just ("$effect", SVar e) <- pres]
      coeffVars = [v | Just ("$coeffectVar", SStrI [SegStr v]) <- pres]
      effVars = [v | Just ("$effectVar", SStrI [SegStr v]) <- pres]
      pCoeffs = [c | Just ("$paramCoeffect", STup [_, SVar c]) <- pres]
      pEffs = [e | Just ("$paramEffect", STup [_, SVar e]) <- pres]
      pCoeffVars = S.fromList [v | Just ("$paramCoeffectVar", STup [_, SStrI [SegStr v]]) <- pres]
      pEffVars = S.fromList [v | Just ("$paramEffectVar", STup [_, SStrI [SegStr v]]) <- pres]
      isPure = any (\case Just ("$pure", _) -> True; _ -> False) pres
      pureConflict =
        [ inDefinition fn (diagnostic EffectError Nothing "signature cannot declare both '| pure' and coeffect/effect clauses")
          | isPure && (not (null coeffs) || not (null effs) || not (null coeffVars) || not (null effVars))
        ]
      badCoeffs =
        [ inDefinition fn (diagnostic EffectError Nothing (unknownCoeffectMsg ctx c))
          | c <- nub (coeffs ++ pCoeffs),
            c /= ioEffect,
            M.notMember c (ccCoeffMap ctx)
        ]
          ++ [ inDefinition fn (diagnostic EffectError Nothing "'IO' is an effect, not a coeffect")
               | ioEffect `elem` (coeffs ++ pCoeffs)
             ]
      badEffs =
        [ inDefinition fn (diagnostic EffectError Nothing (unknownEffectMsg ctx e))
          | e <- nub (effs ++ pEffs),
            not (builtinEffect e),
            M.notMember e (ccEffMap ctx)
        ]
      unboundCoeffVars =
        [ inDefinition fn (diagnostic EffectError Nothing ("unbound coeffect variable '" ++ v ++ "' in signature (must be bound by a callback parameter)"))
          | v <- nub coeffVars,
            S.notMember v pCoeffVars
        ]
      unboundEffVars =
        [ inDefinition fn (diagnostic EffectError Nothing ("unbound effect variable '" ++ v ++ "' in signature (must be bound by a callback parameter)"))
          | v <- nub effVars,
            S.notMember v pEffVars
        ]
   in pureConflict ++ badCoeffs ++ badEffs ++ unboundCoeffVars ++ unboundEffVars
checkEffectSig _ _ = []

unknownCoeffectMsg :: CheckCtx -> Name -> String
unknownCoeffectMsg ctx c =
  if M.member c (ccEffMap ctx)
    then "'" ++ displayName c ++ "' is an effect, not a coeffect"
    else "I can't find a coeffect `" ++ displayName c ++ "`." ++ didYouMean (closest (displayName c) (map displayName (M.keys (ccCoeffMap ctx))))

unknownEffectMsg :: CheckCtx -> Name -> String
unknownEffectMsg ctx e
  | e == ioEffect = "'IO' has no operations: it cannot be performed or handled (raw I/O primitives perform it)"
  | isIOLabel e = "'" ++ e ++ "' is a built-in label of raw I/O and has no operations: it cannot be performed or handled"
  | otherwise =
      if M.member e (ccCoeffMap ctx)
        then "'" ++ displayName e ++ "' is a coeffect, not an effect"
        else "I can't find an effect `" ++ displayName e ++ "`." ++ didYouMean (closest (displayName e) (map displayName (M.keys (ccEffMap ctx))))

-- An operation its effect does not declare. The effect is known here, so
-- the guess is among that effect's own operations.
unknownOperationMsg :: Name -> Name -> [(Name, Ty)] -> String
unknownOperationMsg eff op ops =
  "The effect `" ++ displayName eff ++ "` has no operation `" ++ op ++ "`." ++ didYouMean (closest op (map fst ops))

-- Scope-aware site collection for every top-level binding and eval
collectSiteMap :: [STop] -> M.Map Name [Site]
collectSiteMap tops =
  M.map nub $
    M.fromListWith (++)
      ( [ (fn, clauseSites ps (map (mapGuardE inlineLocalCallbacks) gs) (inlineLocalCallbacks body))
          | TBind fn ps gs body <- tops
        ]
          ++ [ ("main", exprSites False S.empty S.empty S.empty (inlineLocalCallbacks e))
               | TEval e <- tops
             ]
      )

-- Each helper without a contract is summarized once, as the least fixed point
-- of argObligationsIn's rules over the helper graph, one strongly connected
-- component at a time. A walk from each callback visited a helper once for
-- every path to it: two paths more per level of calls, so exponential in the
-- call depth. The sets are the walk's: a path that comes back to a helper adds
-- what the shorter path without the loop adds, with no more provided or
-- handled on the way.
computeHelperObligations :: M.Map Name EffectContract -> M.Map Name HofEffectSig -> M.Map Name (S.Set Int) -> M.Map Name [Site] -> M.Map Name (S.Set Name, S.Set Name)
computeHelperObligations allContracts hofMap sigCallbackPositions helperSites =
  leastByComponent
    (concatMap siteRefs)
    (sitesObligationsIn allContracts hofMap sigCallbackPositions)
    (M.filterWithKey (\t _ -> M.notMember t allContracts) helperSites)
  where
    siteRefs = \case
      SiteRef _ _ t -> [t]
      SiteCall _ _ _ args -> concatMap (argRefs . snd) args
      _ -> []
    argRefs = \case
      ArgVar t -> [t]
      ArgLam ss -> concatMap siteRefs ss
      _ -> []

-- What a callback obliges the caller that passes it to provide (`checkArg` in
-- checkLocalSite): the coeffects it reads and the effects it performs, through
-- the helpers it calls and the callbacks they pass on, less what is provided
-- or handled on the way. A contract, declared or inferred, ends the walk with
-- its own requirements.
argObligationsIn :: M.Map Name EffectContract -> M.Map Name HofEffectSig -> M.Map Name (S.Set Int) -> M.Map Name (S.Set Name, S.Set Name) -> ArgSummary -> (S.Set Name, S.Set Name)
argObligationsIn allContracts hofMap sigCallbackPositions memo = \case
  ArgOther -> (S.empty, S.empty)
  ArgLocal _ -> (S.empty, S.empty)
  ArgVar target -> refObligationsIn allContracts memo target
  ArgLam lamSites -> sitesObligationsIn allContracts hofMap sigCallbackPositions memo lamSites

refObligationsIn :: M.Map Name EffectContract -> M.Map Name (S.Set Name, S.Set Name) -> Name -> (S.Set Name, S.Set Name)
refObligationsIn allContracts memo target
  | Just c <- M.lookup target allContracts = (ecCoeffects c, ecEffects c)
  | otherwise = M.findWithDefault (S.empty, S.empty) target memo

sitesObligationsIn :: M.Map Name EffectContract -> M.Map Name HofEffectSig -> M.Map Name (S.Set Int) -> M.Map Name (S.Set Name, S.Set Name) -> [Site] -> (S.Set Name, S.Set Name)
sitesObligationsIn allContracts hofMap sigCallbackPositions memo = foldl' step (S.empty, S.empty)
  where
    step (accC, accE) = \case
      SiteGet pC c -> (if S.member c pC then accC else S.insert c accC, accE)
      SitePerform _ _ hE ef _ _ -> (accC, if S.member ef hE then accE else S.insert ef accE)
      SiteRef pC hE tgt ->
        let (rC, rE) = refObligationsIn allContracts memo tgt
         in (accC `S.union` (rC `S.difference` pC), accE `S.union` (rE `S.difference` hE))
      SiteCall pC hE cal iargs ->
        let cbPos = callbackPositionsOf sigCallbackPositions cal
            hof = M.findWithDefault emptyHofSig cal hofMap
            foldArg (cA, eA) (i, aSum)
              | S.notMember i cbPos = (cA, eA)
              | otherwise =
                  let (rC, rE) = argObligationsIn allContracts hofMap sigCallbackPositions memo aSum
                      pC' = if S.null (M.findWithDefault S.empty i (hofParamCoeffectVars hof)) then S.empty else rC `S.difference` pC
                      pE' = if S.null (M.findWithDefault S.empty i (hofParamEffectVars hof)) then S.empty else rE `S.difference` hE
                   in (cA `S.union` pC', eA `S.union` pE')
         in foldl' foldArg (accC, accE) iargs
      _ -> (accC, accE)

checkEffectBodies :: CheckCtx -> [Diagnostic]
checkEffectBodies ctx =
  concat
    [ checkFunction ctx fn (M.lookup fn (ccContracts ctx)) sites
      | (fn, sites) <- M.toList (ccSiteMap ctx),
        not (trustedPure fn)
    ]
  where
    trustedPure fn = maybe False (\c -> ecTrusted c && envTrusted (ccEnv ctx) fn) (M.lookup fn (ccContracts ctx))

checkFunction :: CheckCtx -> Name -> Maybe EffectContract -> [Site] -> [Diagnostic]
checkFunction ctx fn mContract sites =
  let (isChecked, isPure, baseC, baseE) = case mContract of
        Just c -> (True, ecPure c, ecCoeffects c, ecEffects c)
        Nothing -> case M.lookup fn (ccInferredContracts ctx) of
          Just c -> (False, False, ecCoeffects c, ecEffects c)
          Nothing -> (False, False, S.empty, S.empty)
      -- parameters declared `(a -> b | pure)` may be passed on as pure
      pureLocals =
        S.fromList
          [ v
            | TBind f ps _ _ <- ccTops ctx,
              f == fn,
              (i, PVar v) <- zip [0 :: Int ..] ps,
              S.member i (M.findWithDefault S.empty fn (ccPureParams ctx))
          ]
      localErrs = concatMap (checkLocalSite ctx fn pureLocals baseC baseE isPure) sites
      seeds = [(Nothing, provC, handE, target) | SiteRef provC handE target <- sites]
      callErrs = bfsCheck ctx fn baseC baseE isChecked isPure (S.singleton (fn, S.empty, S.empty)) (Seq.fromList seeds)
      -- a declared contract without IO is a promise of no raw I/O
      -- (v1.0 Q3, option A3); `main`, `>` statements and functions
      -- without a contract may do I/O
      -- one that lists labels promises no raw I/O but those kinds
      declared = maybe S.empty ecIOLabels mContract
      ioErrs
        | not isChecked || isPure || maybe False ecIO mContract = []
        | otherwise = case evalState (ioReach ctx declared sites) S.empty of
            Nothing -> []
            Just (need, why) -> [inDefinition fn (diagnostic EffectError Nothing ("missing effect '" ++ need ++ "': " ++ why ++ " (declare '| effect " ++ need ++ "')"))]
   in nub (localErrs ++ callErrs ++ ioErrs)

-- Why this body may reach raw I/O its contract does not declare, and what
-- the contract would have to list: an impure primitive, a callee whose
-- contract declares more, or either through an unannotated helper or a
-- callback it passes. `declared` is the contract's labels. With none, any
-- raw I/O is too much and `IO` is asked for, as before there were labels.
-- With some, a primitive is too much when it has a label outside them, or
-- no label at all (then only `IO` will do). Callees with a contract that
-- stays inside `declared` stop the walk: their own check covers them.
ioReach :: CheckCtx -> S.Set Name -> [Site] -> State (S.Set Name) (Maybe (Name, String))
ioReach ctx declared = firstFound . map (ioSite ctx declared)

ioSite :: CheckCtx -> S.Set Name -> Site -> State (S.Set Name) (Maybe (Name, String))
ioSite ctx declared = \case
  SiteRef _ _ t -> ioRef ctx declared t
  SiteCall _ _ t args -> firstFound (ioRef ctx declared t : [ioArg ctx declared a | (_, a) <- args])
  _ -> pure Nothing

ioArg :: CheckCtx -> S.Set Name -> ArgSummary -> State (S.Set Name) (Maybe (Name, String))
ioArg ctx declared = \case
  ArgVar t -> ioRef ctx declared t
  ArgLam ss -> ioReach ctx declared ss
  _ -> pure Nothing

ioRef :: CheckCtx -> S.Set Name -> Name -> State (S.Set Name) (Maybe (Name, String))
ioRef ctx declared t
  | S.member t (ccImpurePrims ctx) =
      let reaches = "it reaches the impure primitive '" ++ displayName t ++ "'"
          ls = fromMaybe (S.singleton ioEffect) (envLabels (ccEnv ctx) t)
       in pure $ case undeclared ls of
            _ | S.null declared -> Just (ioEffect, reaches)
            [] -> Nothing
            need : _
              | need == ioEffect -> Just (ioEffect, reaches ++ ", which no label describes")
              | otherwise -> Just (need, reaches)
  | Just c <- M.lookup t (ccContracts ctx) =
      pure $ case undeclared (declaredIO c) of
        [] -> Nothing
        need : _
          | ecIO c -> Just (ioEffect, "it calls '" ++ displayName t ++ "', which declares IO")
          | otherwise -> Just (if S.null declared then ioEffect else need, "it calls '" ++ displayName t ++ "', which declares " ++ intercalate ", " (S.toList (ecIOLabels c)))
  | Just ss <- M.lookup t (ccSiteMap ctx) = visitHelperWith fmap t (ioReach ctx declared ss)
  | otherwise = pure Nothing
  where
    -- `IO` first: no label makes up for it
    undeclared ls = [ioEffect | S.member ioEffect ls] ++ S.toList (S.delete ioEffect ls `S.difference` declared)

-- Into a helper's body, once per walk: a helper on the way down is
-- looked for already, and one walked before found nothing, or the
-- walk would have ended there. Without the shared set a helper was
-- walked once for every path to it (four more paths per level of
-- calls, as a call is both a reference and a call site), which is
-- exponential in the call depth. What the walk finds names the
-- helpers it went through.
visitHelper :: Name -> State (S.Set Name) (Maybe String) -> State (S.Set Name) (Maybe String)
visitHelper = visitHelperWith id

-- the same for a walk that finds more than the reason (`over` reaches it)
visitHelperWith :: ((String -> String) -> a -> a) -> Name -> State (S.Set Name) (Maybe a) -> State (S.Set Name) (Maybe a)
visitHelperWith over t walk = do
  seen <- get
  if S.member t seen
    then pure Nothing
    else do
      put (S.insert t seen)
      fmap (fmap (over (\why -> why ++ " via '" ++ displayName t ++ "'"))) walk

checkLocalSite :: CheckCtx -> Name -> S.Set Name -> S.Set Name -> S.Set Name -> Bool -> Site -> [Diagnostic]
checkLocalSite ctx fn pureLocals baseC baseE isPure = \case
  SiteWith c
    | M.notMember c (ccCoeffMap ctx) ->
        [inDefinition fn (diagnostic EffectError Nothing (unknownCoeffectMsg ctx c))]
    | otherwise -> []
  SiteGet provC c
    | M.notMember c (ccCoeffMap ctx) ->
        [inDefinition fn (diagnostic EffectError Nothing (unknownCoeffectMsg ctx c))]
    | S.notMember c (baseC `S.union` provC) ->
        let msg =
              if isPure
                then "function declared '| pure' cannot access coeffect '" ++ displayName c ++ "' (not provided in scope)"
                else "coeffect '" ++ displayName c ++ "' is not in scope (declare '| coeffect " ++ displayName c ++ "' or provide it with 'with ... as " ++ displayName c ++ " in { ... }')"
         in [inDefinition fn (diagnostic EffectError Nothing msg)]
    | otherwise -> []
  SiteExit inH
    | not inH -> [inDefinition fn (diagnostic EffectError Nothing "'exit' can only be used inside a 'handle' clause")]
    | otherwise -> []
  SitePerform isFwd inH handE eff op argCount ->
    let fwdErr =
          [ inDefinition fn (diagnostic EffectError Nothing "'forward' can only be used inside a 'handle' clause")
            | isFwd && not inH
          ]
        declAndOpErr = case M.lookup eff (ccEffMap ctx) of
          Nothing -> [inDefinition fn (diagnostic EffectError Nothing (unknownEffectMsg ctx eff))]
          Just ops -> case lookup op ops of
            Nothing ->
              [inDefinition fn (diagnostic EffectError Nothing (unknownOperationMsg eff op ops))]
            Just opTy ->
              let want = tyArity opTy
                  arErr =
                    [ inDefinition fn (diagnostic EffectError Nothing ("operation '" ++ displayName eff ++ "." ++ op ++ "' expects " ++ show want ++ " argument(s), got " ++ show argCount))
                      | argCount /= want
                    ]
                  scopeErr =
                    [ inDefinition fn (diagnostic EffectError Nothing msg)
                      | S.notMember eff (baseE `S.union` handE),
                        let msg
                              | isFwd = "cannot forward '" ++ displayName eff ++ "." ++ op ++ "': no outer handler or '| effect " ++ displayName eff ++ "' in scope"
                              | isPure = "function declared '| pure' cannot perform effect '" ++ displayName eff ++ "' (not handled in scope)"
                              | otherwise = "effect '" ++ displayName eff ++ "' is not in scope (declare '| effect " ++ displayName eff ++ "' or handle it with 'handle ... in { ... }')"
                    ]
               in arErr ++ scopeErr
     in fwdErr ++ declAndOpErr
  SiteHandle armMeta ->
    let armErrs = concatMap checkArm armMeta
        byEff = M.fromListWith (++) [(ef, [op]) | (ef, op, _) <- armMeta]
        covErrs =
          [ inDefinition fn (diagnostic EffectError Nothing ("handler for effect '" ++ displayName ef ++ "' is missing operation(s): " ++ intercalate ", " missing))
            | (ef, handledOps) <- M.toList byEff,
              Just declOps <- [M.lookup ef (ccEffMap ctx)],
              let missing = map fst declOps \\ nub handledOps,
              not (null missing)
          ]
     in armErrs ++ covErrs
    where
      checkArm (ef, op, patCount) = case M.lookup ef (ccEffMap ctx) of
        Nothing -> [inDefinition fn (diagnostic EffectError Nothing (unknownEffectMsg ctx ef))]
        Just ops -> case lookup op ops of
          Nothing -> [inDefinition fn (diagnostic EffectError Nothing (unknownOperationMsg ef op ops))]
          Just opTy ->
            let want = tyArity opTy
             in [ inDefinition fn (diagnostic EffectError Nothing ("handler for '" ++ displayName ef ++ "." ++ op ++ "' expects " ++ show want ++ " pattern(s), got " ++ show patCount))
                  | patCount /= want
                ]
  SiteCall provC handE callee indexedArgs ->
    let cbPos = callbackPositionsOf (ccSigCallbackPositions ctx) callee
        hof = M.findWithDefault emptyHofSig callee (ccHofMap ctx)
        availC = baseC `S.union` provC
        availE = baseE `S.union` handE
        checkArg (i, argSum)
          | S.notMember i cbPos = []
          | otherwise =
              let (reqC, reqE) = argObligationsIn (ccAllContracts ctx) (ccHofMap ctx) (ccSigCallbackPositions ctx) (ccHelperObligations ctx) argSum
                  allowCVars = M.findWithDefault S.empty i (hofParamCoeffectVars hof)
                  allowEVars = M.findWithDefault S.empty i (hofParamEffectVars hof)
                  allowCConc = M.findWithDefault S.empty i (hofParamCoeffects hof)
                  allowEConc = M.findWithDefault S.empty i (hofParamEffects hof)
                  calleePure =
                    maybe False ecPure (M.lookup callee (ccContracts ctx))
                      || S.member i (M.findWithDefault S.empty callee (ccPureParams ctx))
                  -- Proposal B: handlers bind lexically, so a callback's
                  -- effects and coeffects are its caller's, whatever the
                  -- higher-order function. Two exceptions: a callee that
                  -- requires purity, and an exiting effect where the
                  -- callee has no `$exit` twin to stop at it.
                  exitTwin = not (S.null allowEVars) || not (S.null (S.intersection allowEConc (ccExitingSet ctx)))
                  badC = if calleePure then (if S.null allowCVars then reqC `S.difference` allowCConc else S.empty) else S.empty
                  badE = if calleePure then (if S.null allowEVars then reqE `S.difference` allowEConc else S.empty) else S.empty
                  exitE = if calleePure || exitTwin then S.empty else S.intersection reqE (ccExitingSet ctx)
                  disallowedErr =
                    [ inDefinition fn (diagnostic EffectError Nothing ("cannot pass effectful/coeffectful callback to pure higher-order function '" ++ displayName callee ++ "' (" ++ describeCaps badC badE ++ "; discharge locally or use an effectful traversal)"))
                      | not (S.null badC) || not (S.null badE)
                    ]
                      ++ [ inDefinition fn (diagnostic EffectError Nothing ("cannot pass a callback that may exit (" ++ describeCaps S.empty exitE ++ " has a handler that exits) to '" ++ displayName callee ++ "': it would not stop there; use a std/effect traversal such as Effect.traverse, which stops at the exit"))
                           | not (S.null exitE)
                         ]
                  propC = if S.null allowCVars then S.intersection reqC allowCConc else reqC
                  propE = if S.null allowEVars then S.intersection reqE allowEConc else reqE
                  missingCErrs =
                    [ inDefinition fn (diagnostic EffectError Nothing (mkMissingMsg ctx "coeffect" c availC callee Nothing isPure))
                      | c <- S.toList (propC `S.difference` availC)
                    ]
                  missingEErrs =
                    [ inDefinition fn (diagnostic EffectError Nothing (mkMissingMsg ctx "effect" e availE callee Nothing isPure))
                      | e <- S.toList (propE `S.difference` availE)
                    ]
                  -- a `| pure` callee may call its callback: the
                  -- callback must be shown pure, raw I/O included,
                  -- and one the checker cannot see into is refused
                  -- (review bug 3)
                  impureErr
                    | not calleePure || not (S.null badC) || not (S.null badE) = []
                    | otherwise = case argImpurity ctx pureLocals argSum of
                        Nothing -> []
                        Just why -> [inDefinition fn (diagnostic EffectError Nothing ("cannot pass this callback to '" ++ displayName callee ++ "', which " ++ (if S.member i (M.findWithDefault S.empty callee (ccPureParams ctx)) then "requires a pure callback" else "is declared '| pure'") ++ ": " ++ why))]
               in disallowedErr ++ missingCErrs ++ missingEErrs ++ impureErr
     in concatMap checkArg indexedArgs
  SiteRef _ _ _ -> []

describeCaps :: S.Set Name -> S.Set Name -> String
describeCaps cs es =
  intercalate ", " $ filter (not . null)
    [ if S.null cs then "" else "coeffect " ++ intercalate ", " (map displayName (sort (S.toList cs))),
      if S.null es then "" else "effect " ++ intercalate ", " (map displayName (sort (S.toList es)))
    ]

-- Why a callback is not known to be pure: it reaches an impure
-- primitive, performs or requires something, or is an expression
-- the checker cannot follow. Nothing when it is pure. The walk goes
-- into each helper once (visitHelper).
argImpurity :: CheckCtx -> S.Set Name -> ArgSummary -> Maybe String
argImpurity ctx pureLocals a = evalState (argImpurityIn ctx pureLocals (S.empty, S.empty) a) S.empty

-- The coeffects and effects that the callback itself provides and handles
-- around the point looked at. A callback that handles what it performs is as
-- pure as one that performs nothing.
type Settled = (S.Set Name, S.Set Name)

argImpurityIn :: CheckCtx -> S.Set Name -> Settled -> ArgSummary -> State (S.Set Name) (Maybe String)
argImpurityIn ctx pureLocals settled = \case
  ArgOther -> pure (Just "the checker cannot show that it is pure (pass a named function or a lambda)")
  ArgLocal v
    | S.member v pureLocals -> pure Nothing
    | otherwise -> pure (Just ("the checker cannot show that the local '" ++ v ++ "' is pure (declare that parameter `(a -> b | pure)`, or pass a named function or a lambda)"))
  ArgVar target -> refImpurity ctx pureLocals settled target
  ArgLam lamSites -> sitesImpurity ctx pureLocals settled lamSites

-- a local or computed callback passed on inside a helper or a
-- lambda came from upstream: its own call site is checked
nestedImpurity :: CheckCtx -> S.Set Name -> Settled -> ArgSummary -> State (S.Set Name) (Maybe String)
nestedImpurity ctx pureLocals settled = \case
  ArgLocal _ -> pure Nothing
  ArgOther -> pure Nothing
  a -> argImpurityIn ctx pureLocals settled a

refImpurity :: CheckCtx -> S.Set Name -> Settled -> Name -> State (S.Set Name) (Maybe String)
refImpurity ctx pureLocals (provided, handled) target
  | S.member target (ccImpurePrims ctx) = pure (Just ("it reaches the impure primitive '" ++ displayName target ++ "'"))
  | Just c <- M.lookup target (ccContracts ctx), ecPure c = pure Nothing
  | Just c <- M.lookup target (ccContracts ctx), ecIO c = pure (Just ("'" ++ displayName target ++ "' declares IO"))
  | Just c <- M.lookup target (ccContracts ctx), not (S.null (ecIOLabels c)) = pure (Just ("'" ++ displayName target ++ "' declares " ++ intercalate ", " (S.toList (ecIOLabels c))))
  | not (S.null unprovided) || not (S.null unhandled) =
      pure (Just ("'" ++ displayName target ++ "' requires " ++ describeCaps unprovided unhandled))
  -- a helper's body is walked once, so what it may need there is what its own
  -- contract says; every call was held to that contract just above
  | Just nextSites <- M.lookup target (ccSiteMap ctx) = visitHelper target (sitesImpurity ctx pureLocals needs nextSites)
  | otherwise = pure Nothing
  where
    needs = maybe (S.empty, S.empty) (\c -> (ecCoeffects c, ecEffects c)) (M.lookup target (ccAllContracts ctx))
    unprovided = fst needs `S.difference` provided
    unhandled = snd needs `S.difference` handled

sitesImpurity :: CheckCtx -> S.Set Name -> Settled -> [Site] -> State (S.Set Name) (Maybe String)
sitesImpurity ctx pureLocals settled = firstFound . map (siteImpurity ctx pureLocals settled)

siteImpurity :: CheckCtx -> S.Set Name -> Settled -> Site -> State (S.Set Name) (Maybe String)
siteImpurity ctx pureLocals (provided, handled) = \case
  SiteRef p h t -> refImpurity ctx pureLocals (provided <> p, handled <> h) t
  SiteGet p c | S.notMember c (provided <> p) -> pure (Just ("it reads the coeffect '" ++ displayName c ++ "'"))
  SitePerform _ _ h eff op _ | S.notMember eff (handled <> h) -> pure (Just ("it performs '" ++ displayName eff ++ "." ++ op ++ "'"))
  SiteCall p h t args ->
    let here = (provided <> p, handled <> h)
     in firstFound (refImpurity ctx pureLocals here t : [nestedImpurity ctx pureLocals here a | (_, a) <- args])
  _ -> pure Nothing

-- The calls a body makes, nearest first. A helper's own calls join the end of
-- the queue, so diagnostics come in the order of the calls.
bfsCheck :: CheckCtx -> Name -> S.Set Name -> S.Set Name -> Bool -> Bool -> S.Set (Name, S.Set Name, S.Set Name) -> Seq (Maybe Name, S.Set Name, S.Set Name, Name) -> [Diagnostic]
bfsCheck _ _ _ _ _ _ _ Empty = []
bfsCheck ctx fn baseC baseE isChecked isPure seen ((via, provC, handE, target) :<| rest)
  | S.member (target, provC, handE) seen = bfsCheck ctx fn baseC baseE isChecked isPure seen rest
  -- Checked callee: inspect its declared contract and stop here
  | Just calleeC <- M.lookup target (ccAllContracts ctx) =
      let availC = baseC `S.union` provC
          availE = baseE `S.union` handE
          missingC = S.toList (ecCoeffects calleeC `S.difference` availC)
          missingE = S.toList (ecEffects calleeC `S.difference` availE)
          cErrs =
            [ inDefinition fn (diagnostic EffectError Nothing (mkMissingMsg ctx "coeffect" c availC target via isPure))
              | c <- missingC
            ]
          eErrs =
            [ inDefinition fn (diagnostic EffectError Nothing (mkMissingMsg ctx "effect" e availE target via isPure))
              | e <- missingE
            ]
       in cErrs ++ eErrs ++ bfsCheck ctx fn baseC baseE isChecked isPure (S.insert (target, provC, handE) seen) rest
  -- Impure primitive: forbidden inside `| pure`
  | S.member target (ccImpurePrims ctx) =
      let pErrs =
            [ inDefinition fn (diagnostic EffectError Nothing (mkImpureMsg target via))
              | isPure
            ]
       in pErrs ++ bfsCheck ctx fn baseC baseE isChecked isPure (S.insert (target, provC, handE) seen) rest
  -- Unchecked helper with a body: walk through it so checked callers
  -- cannot launder effects or impure primitives through it
  | isChecked, Just nextSites <- M.lookup target (ccSiteMap ctx) =
      let nextVia = Just (maybe target id via)
          nextSeeds = [(nextVia, p', h', nxt) | SiteRef p' h' nxt <- nextSites]
       in bfsCheck ctx fn baseC baseE isChecked isPure (S.insert (target, provC, handE) seen) (rest <> Seq.fromList nextSeeds)
  | otherwise = bfsCheck ctx fn baseC baseE isChecked isPure (S.insert (target, provC, handE) seen) rest

-- an inferred callee names where the requirement comes from, as an
-- unchecked helper used to: "required by ORIGIN via FIRST-HOP"
-- Two modules may each declare the same name: when the other one is in scope, the
-- message says that it is not the one that is missing.
mkMissingMsg :: CheckCtx -> String -> Name -> S.Set Name -> Name -> Maybe Name -> Bool -> String
mkMissingMsg ctx kind cap inScope callee via pureFn =
  let path = if M.member callee (ccInferredContracts ctx) then chainOf ctx callee cap else []
      origin = if null path then callee else last path
      firstHop = case (via, path) of
        (Just v, _) -> Just v
        (Nothing, _ : _) -> Just callee
        _ -> Nothing
      loc = case firstHop of
        Nothing -> "required by '" ++ displayName origin ++ "'"
        Just v -> "required by '" ++ displayName origin ++ "' via '" ++ displayName v ++ "'"
      another = if any (\c -> c /= cap && displayName c == displayName cap) (S.toList inScope)
        then "; the '" ++ displayName cap ++ "' in scope here is another module's" else ""
   in if pureFn
        then "function declared '| pure' cannot require " ++ kind ++ " '" ++ displayName cap ++ "' (" ++ loc ++ ")"
        else "missing " ++ kind ++ " '" ++ displayName cap ++ "' (" ++ loc ++ ")" ++ another

mkImpureMsg :: Name -> Maybe Name -> String
mkImpureMsg prim via =
  case via of
    Nothing -> "function declared '| pure' cannot call impure primitive '" ++ displayName prim ++ "'"
    Just v -> "function declared '| pure' cannot reach impure primitive '" ++ displayName prim ++ "' via '" ++ displayName v ++ "'"

-- ---- Effect & coeffect lowering helpers ------------------------------------

data LowerCtx = LowerCtx
  { lcTracing :: Bool,
    lcEmitHelpers :: Bool,
    lcCoeffTypes :: M.Map Name Ty,
    lcEffMap :: M.Map Name [(Name, Ty)],
    lcContracts :: M.Map Name EffectContract,
    lcExitingEffs :: S.Set Name,
    lcHofExitParams :: M.Map Name (S.Set Int),
    lcSigParamTys :: M.Map Name [Ty],
    lcUserArities :: M.Map Name Int
  }

buildLowerCtx :: Bool -> EffectResult -> Bool -> [STop] -> LowerCtx
buildLowerCtx tracing res emitHelpers tops =
  let exitingEffs = effectExitingEffects res
      hofExitParams =
        if S.null exitingEffs
          then M.empty
          else
            M.fromList
              [ (fn, ps)
                | (fn, h) <- M.toList (effectHofMap res),
                  let varPs = M.keysSet (M.filter (not . S.null) (hofParamEffectVars h)),
                  let concPs = M.keysSet (M.filter (not . S.null . S.intersection exitingEffs) (hofParamEffects h)),
                  let ps = varPs `S.union` concPs,
                  not (S.null ps)
              ]
      sigParamTys = M.fromList [(fn, as) | TSig fn (as, _) _ <- tops]
      userArities =
        M.fromList [(fn, length as) | TSig fn (as, _) _ <- tops]
          `M.union` M.fromList [(fn, length ps) | TBind fn ps _ _ <- tops]
   in LowerCtx
        { lcTracing = tracing,
          lcEmitHelpers = emitHelpers,
          lcCoeffTypes = effectDeclaredCoeffects res,
          lcEffMap = effectDeclaredEffects res,
          lcContracts = effectContractsMap res,
          lcExitingEffs = exitingEffs,
          lcHofExitParams = hofExitParams,
          lcSigParamTys = sigParamTys,
          lcUserArities = userArities
        }

traceStmt :: LowerCtx -> String -> [SStmt]
traceStmt ctx msg = [SUnit (SApp (SVar "EffectTrace.emit") (SStrI [SegStr msg])) | lcTracing ctx]

traceStmtExpr :: LowerCtx -> SExpr -> [SStmt]
traceStmtExpr ctx e = [SUnit (SApp (SVar "EffectTrace.emit") e) | lcTracing ctx]

redactedLabel :: Name -> String
redactedLabel c = displayName c ++ if isSensitiveName c then " <redacted>" else ""

coeffectsOf :: LowerCtx -> Name -> [Name]
coeffectsOf ctx fn = maybe [] orderedCoeffects (M.lookup fn (lcContracts ctx))

effectsOf :: LowerCtx -> Name -> [Name]
effectsOf ctx fn = maybe [] orderedEffects (M.lookup fn (lcContracts ctx))

fnCanExit :: LowerCtx -> Name -> Bool
fnCanExit ctx fn = any (`S.member` lcExitingEffs ctx) (effectsOf ctx fn)

handlerRecTy :: LowerCtx -> Name -> Ty
handlerRecTy ctx eff =
  let ops = M.findWithDefault [] eff (lcEffMap ctx)
      isExit = S.member eff (lcExitingEffs ctx)
   in TRecT [(op, if isExit then wrapReturnResult "$ex" t else t) | (op, t) <- ops] Nothing

freshName :: String -> State Int Name
freshName prefix = do
  i <- get
  put (i + 1)
  pure (prefix ++ show i)

lowerTop :: LowerCtx -> STop -> State Int [STop]
lowerTop ctx = \case
  t@(TCoeffect c ty)
    | lcEmitHelpers ctx ->
        let h = coeffectCheckName c
         in pure
              [ t,
                TSig h ([ty], ty) [],
                TBind h [PVar "$ce_x"] [] (SVar "$ce_x")
              ]
    | otherwise -> pure [t]
  TSig fn (as, r) pres ->
    let cs = coeffectsOf ctx fn
        es = effectsOf ctx fn
        k = length cs + length es
        cTys = [M.findWithDefault TOther c (lcCoeffTypes ctx) | c <- cs]
        eTys = [handlerRecTy ctx e | e <- es]
        (paramPres, markers) = splitPres pres
        shiftedParamPres = map (fmap (\(v, e) -> (v, shiftArgRefs k e))) paramPres
        baseSig =
          if k == 0
            then TSig fn (as, r) pres
            else
              let r' = if fnCanExit ctx fn then TCon "Result" [r, TVarT "$ex"] else r
                  pres' = replicate k Nothing ++ shiftedParamPres ++ markers
               in TSig fn (cTys ++ eTys ++ as, r') pres'
        exitTwinSig = case M.lookup fn (lcHofExitParams ctx) of
          Nothing -> []
          Just effPs ->
            let asExit = [if S.member i effPs then wrapReturnResult "$ex" t else t | (i, t) <- zip [0 :: Int ..] as]
                -- the twin keeps the declared work / alloc / live / size
                -- bounds: an exiting handler is not a route around them
                -- (review bug 7; proposal §21)
                presExit = replicate k Nothing ++ shiftedParamPres ++ markers
             in [TSig (fn ++ "$exit") (cTys ++ eTys ++ asExit, TCon "Result" [r, TVarT "$ex"]) presExit]
     in pure (baseSig : exitTwinSig)
  TBind fn ps gs body ->
    let cs = coeffectsOf ctx fn
        es = effectsOf ctx fn
        hC = ["$ce." ++ show i | (i, _) <- zip [0 :: Int ..] cs]
        hE = ["$ef." ++ show i | (i, _) <- zip [0 :: Int ..] es]
        cEnv0 = M.fromList (zip cs hC)
        eEnv0 = M.fromList (zip es hE)
        bound0 = S.fromList (hC ++ hE ++ concatMap patVars ps)
        exMode = fnCanExit ctx fn
     in do
          (gs', bound1) <- lowerGuards ctx cEnv0 eEnv0 bound0 gs
          body' <-
            if exMode
              then lowerExitE ctx M.empty False cEnv0 eEnv0 bound1 body
              else lowerPureE ctx cEnv0 eEnv0 bound1 body
          let baseBind = TBind fn (map PVar (hC ++ hE) ++ ps) gs' body'
          exitTwinBind <- case M.lookup fn (lcHofExitParams ctx) of
            Nothing -> pure []
            Just effPs -> do
              let pTys = M.findWithDefault [] fn (lcSigParamTys ctx)
                  exitCbs =
                    M.fromList
                      [ (cbName, if i < length pTys then tyArity (pTys !! i) else 1)
                        | (i, PVar cbName) <- zip [0 :: Int ..] ps,
                          S.member i effPs
                      ]
              bodyExit <- lowerExitE ctx exitCbs False cEnv0 eEnv0 bound1 body
              pure [TBind (fn ++ "$exit") (map PVar (hC ++ hE) ++ ps) gs' bodyExit]
          pure (baseBind : exitTwinBind)
  TEval e -> do
    e' <- lowerPureE ctx M.empty M.empty S.empty e
    pure [TEval e']
  t -> pure [t]

splitPres :: [Maybe (Name, SExpr)] -> ([Maybe (Name, SExpr)], [Maybe (Name, SExpr)])
splitPres = foldr step ([], [])
  where
    step entry@(Just ('$' : _, _)) (ps, ms) = (ps, entry : ms)
    step entry (ps, ms) = (entry : ps, ms)

shiftArgRefs :: Int -> SExpr -> SExpr
shiftArgRefs k = go
  where
    go = \case
      SVar v | "$arg" `isPrefixOf` v ->
        let rest = drop 4 v
            (digits, tail') = span (\c -> c >= '0' && c <= '9') rest
         in case (digits, tail') of
              (_ : _, '.' : _) -> SVar ("$arg" ++ show (read digits + k :: Int) ++ tail')
              _ -> SVar v
      SMark o e -> SMark o (go e)
      SApp a b -> SApp (go a) (go b)
      SBin op a b -> SBin op (go a) (go b)
      SUnary op a -> SUnary op (go a)
      SDelay a -> SDelay (go a)
      SForce a -> SForce (go a)
      e -> e

lowerGuards :: LowerCtx -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> [SGuard] -> State Int ([SGuard], S.Set Name)
lowerGuards _ _ _ bs [] = pure ([], bs)
lowerGuards ctx cEnv eEnv bs (GBool e : rest) = do
  e' <- lowerPureE ctx cEnv eEnv bs e
  (rest', bs') <- lowerGuards ctx cEnv eEnv bs rest
  pure (GBool e' : rest', bs')
lowerGuards ctx cEnv eEnv bs (GPat p e : rest) = do
  e' <- lowerPureE ctx cEnv eEnv bs e
  let bs1 = bs `S.union` S.fromList (patVars p)
  (rest', bs') <- lowerGuards ctx cEnv eEnv bs1 rest
  pure (GPat p e' : rest', bs')

-- Build hidden-arg call head for a top-level function `fn`
applyHidden :: LowerCtx -> M.Map Name Name -> M.Map Name Name -> Name -> SExpr
applyHidden ctx cEnv eEnv fn = applyHiddenFor ctx cEnv eEnv fn fn

applyHiddenFor :: LowerCtx -> M.Map Name Name -> M.Map Name Name -> Name -> Name -> SExpr
applyHiddenFor ctx cEnv eEnv sigFn targetFn =
  let cArgs = [SVar (M.findWithDefault ("$ce_missing." ++ c) c cEnv) | c <- coeffectsOf ctx sigFn]
      eArgs = [SVar (M.findWithDefault ("$ef_missing." ++ e) e eEnv) | e <- effectsOf ctx sigFn]
   in foldl' SApp (SVar targetFn) (cArgs ++ eArgs)

-- Wrap an outer exiting handler record so its `Err e` lifts to `Err (Err e)`
-- inside a nested exiting `handle` scope.
liftOuterHandler :: LowerCtx -> Name -> Name -> State Int (Name, SStmt)
liftOuterHandler ctx eff outerVar = do
  liftedVar <- freshName "$ef_lift"
  let ops = M.findWithDefault [] eff (lcEffMap ctx)
  fields <- mapM (liftOp outerVar) ops
  pure (liftedVar, SBind liftedVar [] (SRec fields))
  where
    liftOp v (op, opTy) = do
      let ar = tyArity opTy
      ps <- mapM (\i -> freshName ("$la" ++ show i ++ "_")) [0 .. ar - 1]
      rVar <- freshName "$lr"
      eVar <- freshName "$le"
      let call = foldl' SApp (SProj (SVar v) [op]) (map SVar ps)
          body =
            SCase
              call
              [ (PCon "Ok" [PVar rVar], SApp (SVar "Ok") (SVar rVar)),
                (PCon "Err" [PVar eVar], SApp (SVar "Err") (SApp (SVar "Err") (SVar eVar)))
              ]
      pure (op, if null ps then body else SLam ps body)

-- Build handler record bindings for `SHandle arms body`.
-- `inOuterExit`: True iff the enclosing `handle` itself sits inside an
-- exiting context (so its own `exit` produces `Err (Ok v)` while outer
-- exits produce `Err (Err e)`).
buildHandlers :: LowerCtx -> Bool -> Bool -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> [SHandlerArm] -> State Int ([SStmt], M.Map Name Name)
buildHandlers ctx thisHasExit inOuterExit cEnv outerEEnv bs arms = do
  let handledEffList = nub (map shEffect arms)
      needLift = thisHasExit && inOuterExit
  -- If we are in an exiting outer scope and THIS handler also exits,
  -- lift all outer exiting handlers so outer exits stay distinct (`Err (Err e)`).
  (liftStmts, liftedOuterEnv) <-
    if needLift
      then do
        let toLift = [(e, v) | (e, v) <- M.toList outerEEnv, S.member e (lcExitingEffs ctx)]
        pairs <- mapM (\(e, v) -> (\r -> (e, r)) <$> liftOuterHandler ctx e v) toLift
        let stmts = [st | (_, (_, st)) <- pairs]
            env' = M.union (M.fromList [(e, lv) | (e, (lv, _)) <- pairs]) outerEEnv
        pure (stmts, env')
      else pure ([], outerEEnv)
  -- Build each newly handled effect record (using `liftedOuterEnv` for
  -- arm bodies so `forward` / outer calls inside arms lift outer exits too)
  effRecords <- mapM (buildOne needLift liftedOuterEnv) handledEffList
  let recStmts = [st | (_, _, st) <- effRecords]
      bodyEEnv = M.union (M.fromList [(ef, var) | (ef, var, _) <- effRecords]) liftedOuterEnv
  pure (liftStmts ++ recStmts, bodyEEnv)
  where
    buildOne needLift armOuterEEnv eff = do
      hVar <- freshName "$eh"
      let declOps = M.findWithDefault [] eff (lcEffMap ctx)
          effIsExit = S.member eff (lcExitingEffs ctx)
      fields <- mapM (buildOp needLift armOuterEEnv eff effIsExit) declOps
      pure (eff, hVar, SBind hVar [] (SRec fields))
    buildOp needLift armOuterEEnv eff effIsExit (op, opTy) = do
      let opArms = [a | a <- arms, shEffect a == eff, shOp a == op]
          ar = tyArity opTy
      case opArms of
        [SHandlerArm _ _ ps body] | all isSimplePat ps -> do
          pNames <- mapM (\p -> case p of PVar n -> pure n; _ -> freshName "$hp") ps
          let bs' = bs `S.union` S.fromList pNames
          body' <- lowerArmBody needLift effIsExit cEnv armOuterEEnv bs' body
          pure (op, if null pNames then body' else SLam pNames body')
        _ -> do
          pNames <- mapM (\i -> freshName ("$ha" ++ show i ++ "_")) [0 .. ar - 1]
          let scrut = case pNames of
                [p] -> SVar p
                _ -> STup (map SVar pNames)
          caseArms <-
            mapM
              ( \(SHandlerArm _ _ ps body) -> do
                  let pat = case ps of
                        [p] -> p
                        _ -> PTup ps
                      bs' = bs `S.union` S.fromList (concatMap patVars ps)
                  body' <- lowerArmBody needLift effIsExit cEnv armOuterEEnv bs' body
                  pure (pat, body')
              )
              opArms
          let fallback = (PWild, SApp (SVar "error") (SStrI [SegStr ("non-exhaustive handler for " ++ displayName eff ++ "." ++ op)]))
              bodyExpr = SCase scrut (caseArms ++ [fallback])
          pure (op, if null pNames then bodyExpr else SLam pNames bodyExpr)
    isSimplePat (PVar _) = True
    isSimplePat PWild = True
    isSimplePat _ = False
    lowerArmBody needLift effIsExit cEnv' armEEnv bs' body
      | not effIsExit = lowerPureE ctx cEnv' armEEnv bs' body
      | otherwise = lowerExitE ctx M.empty needLift cEnv' armEEnv bs' body

-- ---- Pure (non-exiting) expression lowering ----------------------------
lowerPureE :: LowerCtx -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> SExpr -> State Int SExpr
lowerPureE ctx cEnv eEnv bs = \case
  SMark o e -> SMark o <$> lowerPureE ctx cEnv eEnv bs e
  SGet c -> pure (SVar (M.findWithDefault ("$ce_missing." ++ c) c cEnv))
  SWith False prov c body -> do
    prov' <- lowerPureE ctx cEnv eEnv bs prov
    v <- freshName "$ce_w"
    let cEnv' = M.insert c v cEnv
        bs' = S.insert v bs
    body' <- lowerPureE ctx cEnv' eEnv bs' body
    let checkedProv =
          if M.member c (lcCoeffTypes ctx)
            then SApp (SVar (coeffectCheckName c)) prov'
            else prov'
    if lcTracing ctx
      then do
        rVar <- freshName "$ce_tr"
        pure $ SBlock (SBind v [] checkedProv : traceStmt ctx ("[trace] provide.enter " ++ redactedLabel c) ++ [SBind rVar [] body'] ++ traceStmt ctx ("[trace] provide.exit " ++ displayName c)) (SVar rVar)
      else pure (SBlock [SBind v [] checkedProv] body')
  SWith True prov c body -> do
    prov' <- lowerPureE ctx cEnv eEnv bs prov
    pVar <- freshName "$ce_p"
    eVar <- freshName "$ce_e"
    vVar <- freshName "$ce_v"
    wVar <- freshName "$ce_w"
    rVar <- freshName "$ce_r"
    reVar <- freshName "$ce_re"
    let cEnv' = M.insert c wVar cEnv
        bs' = bs `S.union` S.fromList [pVar, vVar, wVar]
    body' <- lowerPureE ctx cEnv' eEnv bs' body
    let checkedVal =
          if M.member c (lcCoeffTypes ctx)
            then SApp (SVar (coeffectCheckName c)) (SVar vVar)
            else SVar vVar
    pure $
      SBlock
        (SBind pVar [] prov' : traceStmt ctx ("[trace] managed.acquire " ++ redactedLabel c))
        ( SCase
            (SApp (SProj (SVar pVar) ["acquire"]) (SVar "Unit"))
            [ (PCon "Err" [PVar eVar], SBlock (traceStmt ctx ("[trace] managed.acquire.err " ++ displayName c)) (SApp (SVar "Err") (SVar eVar))),
              ( PCon "Ok" [PVar vVar],
                SBlock
                  ( [ SBind wVar [] checkedVal,
                      SBind rVar [] body'
                    ]
                      ++ traceStmt ctx ("[trace] managed.release " ++ displayName c)
                  )
                  ( SCase
                      (SApp (SProj (SVar pVar) ["release"]) (SVar wVar))
                      [ (PCon "Err" [PVar reVar], SApp (SVar "Err") (SVar reVar)),
                        (PCon "Ok" [PWild], SApp (SVar "Ok") (SVar rVar))
                      ]
                  )
              )
            ]
        )
  SPerform isFwd eff op args -> do
    args' <- mapM (lowerPureE ctx cEnv eEnv bs) args
    let hVar = M.findWithDefault ("$ef_missing." ++ eff) eff eEnv
        call = foldl' SApp (SProj (SVar hVar) [op]) args'
        verb = if isFwd then "forward " else "perform "
    pure (if lcTracing ctx then SBlock (traceStmt ctx ("[trace] " ++ verb ++ displayName eff ++ "." ++ op)) call else call)
  SHandle arms body -> do
    let thisHasExit = any (exprHasExit . shBody) arms
        handledEffs = S.fromList (map shEffect arms)
        bodyUsesExit = thisHasExit || not (S.null (S.intersection handledEffs (lcExitingEffs ctx)))
    (hStmts, bodyEEnv) <- buildHandlers ctx thisHasExit False cEnv eEnv bs arms
    if bodyUsesExit
      then do
        bodyRes <- lowerExitE ctx M.empty False cEnv bodyEEnv bs body
        vOk <- freshName "$eh_ok"
        vEx <- freshName "$eh_ex"
        pure $
          SBlock
            hStmts
            ( SCase
                bodyRes
                [ (PCon "Ok" [PVar vOk], SVar vOk),
                  (PCon "Err" [PVar vEx], SVar vEx)
                ]
            )
      else do
        body' <- lowerPureE ctx cEnv bodyEEnv bs body
        pure (SBlock hStmts body')
  SExit e -> lowerPureE ctx cEnv eEnv bs e -- unreachable after checkEffects
  SStage lbl body -> do
    lbl' <- lowerPureE ctx cEnv eEnv bs lbl
    sVar <- freshName "$stage_lbl"
    body' <- lowerPureE ctx cEnv eEnv bs body
    if lcTracing ctx
      then do
        lVar <- freshName "$stage_lv"
        rVar <- freshName "$stage_rv"
        pure $
          SBlock
            ( [ SBind lVar [] lbl',
                SBind sVar [] (SApp (SVar "String.len") (SVar lVar))
              ]
                ++ traceStmtExpr ctx (SStrI [SegStr "[trace] stage.enter ", SegExpr (SVar lVar)])
                ++ [SBind rVar [] body']
                ++ traceStmtExpr ctx (SStrI [SegStr "[trace] stage.exit ", SegExpr (SVar lVar)])
            )
            (SVar rVar)
      else pure (SBlock [SBind sVar [] (SApp (SVar "String.len") lbl')] body')
  SVar fn
    | S.notMember fn bs,
      not (null (coeffectsOf ctx fn)) || not (null (effectsOf ctx fn)) ->
        pure (applyHidden ctx cEnv eEnv fn)
    | otherwise -> pure (SVar fn)
  SApp a b -> SApp <$> lowerPureE ctx cEnv eEnv bs a <*> lowerPureE ctx cEnv eEnv bs b
  SLam ps e -> SLam ps <$> lowerPureE ctx cEnv eEnv (bs `S.union` S.fromList ps) e
  SDelay e -> SDelay <$> lowerPureE ctx cEnv eEnv bs e
  SForce e -> SForce <$> lowerPureE ctx cEnv eEnv bs e
  SBlock ss e -> do
    (ss', bs') <- lowerPureStmts ctx cEnv eEnv bs ss
    e' <- lowerPureE ctx cEnv eEnv bs' e
    pure (SBlock ss' e')
  SCase x arms -> do
    x' <- lowerPureE ctx cEnv eEnv bs x
    arms' <- mapM (\(p, e) -> (,) p <$> lowerPureE ctx cEnv eEnv (bs `S.union` S.fromList (patVars p)) e) arms
    pure (SCase x' arms')
  SBin op a b -> SBin op <$> lowerPureE ctx cEnv eEnv bs a <*> lowerPureE ctx cEnv eEnv bs b
  SUnary op a -> SUnary op <$> lowerPureE ctx cEnv eEnv bs a
  SProj e fs -> (\e' -> SProj e' fs) <$> lowerPureE ctx cEnv eEnv bs e
  SRec fs -> SRec <$> mapM (\(k, e) -> (,) k <$> lowerPureE ctx cEnv eEnv bs e) fs
  SUpd m as -> SUpd <$> lowerPureE ctx cEnv eEnv bs m <*> mapM (\(p, e) -> (,) p <$> lowerPureE ctx cEnv eEnv bs e) as
  STup es -> STup <$> mapM (lowerPureE ctx cEnv eEnv bs) es
  SList es -> SList <$> mapM (lowerPureE ctx cEnv eEnv bs) es
  SStrI segs -> SStrI <$> mapM (\case SegExpr e -> SegExpr <$> lowerPureE ctx cEnv eEnv bs e; s -> pure s) segs
  SInt i -> pure (SInt i)

lowerPureStmts :: LowerCtx -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> [SStmt] -> State Int ([SStmt], S.Set Name)
lowerPureStmts _ _ _ bs [] = pure ([], bs)
lowerPureStmts ctx cEnv eEnv bs (SBind n ps e : rest) = do
  e' <- lowerPureE ctx cEnv eEnv (bindingScope bs n ps e) e
  (rest', bs2) <- lowerPureStmts ctx cEnv eEnv (S.insert n bs) rest
  pure (SBind n ps e' : rest', bs2)
lowerPureStmts ctx cEnv eEnv bs (SBindPat p e : rest) = do
  e' <- lowerPureE ctx cEnv eEnv bs e
  let bs1 = bs `S.union` S.fromList (patVars p)
  (rest', bs2) <- lowerPureStmts ctx cEnv eEnv bs1 rest
  pure (SBindPat p e' : rest', bs2)
lowerPureStmts ctx cEnv eEnv bs (SUnit e : rest) = do
  e' <- lowerPureE ctx cEnv eEnv bs e
  (rest', bs2) <- lowerPureStmts ctx cEnv eEnv bs rest
  pure (SUnit e' : rest', bs2)

-- ---- Exiting expression lowering (produces `Result T ExitTy`) ----------
bindExit :: SExpr -> (SExpr -> State Int SExpr) -> State Int SExpr
bindExit resExpr k = do
  vOk <- freshName "$ex_v"
  vErr <- freshName "$ex_e"
  cont <- k (SVar vOk)
  pure $
    SCase
      resExpr
      [ (PCon "Err" [PVar vErr], SApp (SVar "Err") (SVar vErr)),
        (PCon "Ok" [PVar vOk], cont)
      ]

evalListExit :: LowerCtx -> M.Map Name Int -> Bool -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> [SExpr] -> ([SExpr] -> State Int SExpr) -> State Int SExpr
evalListExit _ _ _ _ _ _ [] k = k []
evalListExit ctx exitCbs tagIn cEnv eEnv bs (e : es) k =
  if exprMayExit ctx exitCbs bs e
    then do
      r <- lowerExitE ctx exitCbs tagIn cEnv eEnv bs e
      bindExit r (\v -> evalListExit ctx exitCbs tagIn cEnv eEnv bs es (\vs -> k (v : vs)))
    else do
      e' <- lowerPureE ctx cEnv eEnv bs e
      evalListExit ctx exitCbs tagIn cEnv eEnv bs es (\vs -> k (e' : vs))

-- Does a callback expression passed to an effect-polymorphic HOF return
-- a `Result` (i.e. invoke an exiting effect or an exiting callback var)?
cbArgMayExit :: LowerCtx -> M.Map Name Int -> S.Set Name -> SExpr -> Bool
cbArgMayExit ctx exitCbs bs = \case
  SMark _ e -> cbArgMayExit ctx exitCbs bs e
  SVar v -> M.member v exitCbs || (S.notMember v bs && fnCanExit ctx v)
  SLam ps b -> exprMayExit ctx exitCbs (bs `S.union` S.fromList ps) b
  e@(SApp _ _) -> case flattenApp e of
    (SVar fn, _) -> M.member fn exitCbs || (S.notMember fn bs && fnCanExit ctx fn)
    _ -> False
  _ -> False

lowerExitCallback :: LowerCtx -> M.Map Name Int -> Bool -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> Int -> SExpr -> State Int SExpr
lowerExitCallback ctx exitCbs tagIn cEnv eEnv bs arity arg = case arg of
  SMark o e -> SMark o <$> lowerExitCallback ctx exitCbs tagIn cEnv eEnv bs arity e
  SLam ps b
    | exprMayExit ctx exitCbs (bs `S.union` S.fromList ps) b ->
        SLam ps <$> lowerExitE ctx exitCbs tagIn cEnv eEnv (bs `S.union` S.fromList ps) b
  _
    | cbArgMayExit ctx exitCbs bs arg ->
        lowerPureE ctx cEnv eEnv bs arg
    | otherwise -> do
        arg' <- lowerPureE ctx cEnv eEnv bs arg
        ps <- mapM (\i -> freshName ("$cb" ++ show i ++ "_")) [0 .. arity - 1]
        let call = foldl' SApp arg' (map SVar ps)
            wrapped = SApp (SVar "Ok") call
        pure (if null ps then wrapped else SLam ps wrapped)

evalHofArgsExit :: LowerCtx -> M.Map Name Int -> Bool -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> S.Set Int -> [Ty] -> [(Int, SExpr)] -> ([SExpr] -> State Int SExpr) -> State Int SExpr
evalHofArgsExit _ _ _ _ _ _ _ _ [] k = k []
evalHofArgsExit ctx exitCbs tagIn cEnv eEnv bs effPs paramTys ((i, arg) : rest) k
  | S.member i effPs = do
      let cbArity = if i < length paramTys then tyArity (paramTys !! i) else 1
      arg' <- lowerExitCallback ctx exitCbs tagIn cEnv eEnv bs cbArity arg
      evalHofArgsExit ctx exitCbs tagIn cEnv eEnv bs effPs paramTys rest (\vs -> k (arg' : vs))
  | exprMayExit ctx exitCbs bs arg = do
      r <- lowerExitE ctx exitCbs tagIn cEnv eEnv bs arg
      bindExit r (\v -> evalHofArgsExit ctx exitCbs tagIn cEnv eEnv bs effPs paramTys rest (\vs -> k (v : vs)))
  | otherwise = do
      arg' <- lowerPureE ctx cEnv eEnv bs arg
      evalHofArgsExit ctx exitCbs tagIn cEnv eEnv bs effPs paramTys rest (\vs -> k (arg' : vs))

-- Conservative syntactic check: can `e` evaluate an exiting perform, an
-- exiting call, an exiting callback parameter, or `SExit`?
exprMayExit :: LowerCtx -> M.Map Name Int -> S.Set Name -> SExpr -> Bool
exprMayExit ctx exitCbs bs = \case
  SMark _ e -> exprMayExit ctx exitCbs bs e
  SExit _ -> True
  SStage l b -> exprMayExit ctx exitCbs bs l || exprMayExit ctx exitCbs bs b
  SPerform _ eff _ as -> S.member eff (lcExitingEffs ctx) || any (exprMayExit ctx exitCbs bs) as
  SHandle arms b ->
    let handled = S.fromList (map shEffect arms)
        -- If a nested handle catches its own exit, it can only propagate
        -- outer exits if b or an arm performs/calls an outer exiting effect.
        armMay = any (\a -> exprMayExit ctx exitCbs (bs `S.union` S.fromList (concatMap patVars (shPats a))) (shBody a)) arms
        bodyMay = exprMayExit ctx exitCbs bs b
     in not (S.null handled) && (armMay || bodyMay) || bodyMay
  SWith _ p _ b -> exprMayExit ctx exitCbs bs p || exprMayExit ctx exitCbs bs b
  e0@(SApp a b) ->
    case flattenApp e0 of
      (SVar f, args)
        | Just ar <- M.lookup f exitCbs,
          length args == ar ->
            True
      (SVar fn, args)
        | S.notMember fn bs,
          Just effPs <- M.lookup fn (lcHofExitParams ctx),
          Just ar <- M.lookup fn (lcUserArities ctx),
          length args == ar,
          any (\i -> i < length args && cbArgMayExit ctx exitCbs bs (args !! i)) (S.toList effPs) ->
            True
      _ -> exprMayExit ctx exitCbs bs a || exprMayExit ctx exitCbs bs b
  SVar fn -> S.notMember fn bs && fnCanExit ctx fn
  SLam _ _ -> False
  SDelay _ -> False
  SForce a -> exprMayExit ctx exitCbs bs a
  SBlock ss e -> any stmtMay ss || exprMayExit ctx exitCbs bs e
  SCase x arms -> exprMayExit ctx exitCbs bs x || any (\(p, e) -> exprMayExit ctx exitCbs (bs `S.union` S.fromList (patVars p)) e) arms
  SBin _ a b -> exprMayExit ctx exitCbs bs a || exprMayExit ctx exitCbs bs b
  SUnary _ a -> exprMayExit ctx exitCbs bs a
  SProj e _ -> exprMayExit ctx exitCbs bs e
  SRec fs -> any (exprMayExit ctx exitCbs bs . snd) fs
  SUpd m as -> exprMayExit ctx exitCbs bs m || any (exprMayExit ctx exitCbs bs . snd) as
  STup es -> any (exprMayExit ctx exitCbs bs) es
  SList es -> any (exprMayExit ctx exitCbs bs) es
  SStrI segs -> any (\case SegExpr e -> exprMayExit ctx exitCbs bs e; _ -> False) segs
  _ -> False
  where
    stmtMay = \case
      SBind _ [] e -> exprMayExit ctx exitCbs bs e
      SBind n ps e -> isFallthrough n && exprMayExit ctx exitCbs (bs `S.union` S.fromList ps) e
      SBindPat _ e -> exprMayExit ctx exitCbs bs e
      SUnit e -> exprMayExit ctx exitCbs bs e

flattenApp :: SExpr -> (SExpr, [SExpr])
flattenApp (SMark _ e) = flattenApp e
flattenApp (SApp f a) = let (h, as) = flattenApp f in (h, as ++ [a])
flattenApp e = (e, [])

-- `tagIn`: True when lowering a handler arm inside a nested exiting handler,
-- so `exit v` returns `Err (Ok v)` instead of `Err v`.
lowerExitE :: LowerCtx -> M.Map Name Int -> Bool -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> SExpr -> State Int SExpr
lowerExitE ctx exitCbs tagIn cEnv eEnv bs e0 = case e0 of
  SMark o e -> SMark o <$> lowerExitE ctx exitCbs tagIn cEnv eEnv bs e
  SExit v ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [v] $ \[v'] ->
      let payload = if tagIn then SApp (SVar "Ok") v' else v'
          res = SApp (SVar "Err") payload
       in pure (if lcTracing ctx then SBlock (traceStmt ctx "[trace] handler.exit") res else res)
  SStage lbl body ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [lbl] $ \[lbl'] -> do
      sVar <- freshName "$stage_lbl"
      body' <- lowerExitE ctx exitCbs tagIn cEnv eEnv bs body
      if lcTracing ctx
        then do
          lVar <- freshName "$stage_lv"
          rVar <- freshName "$stage_rv"
          pure $
            SBlock
              ( [ SBind lVar [] lbl',
                  SBind sVar [] (SApp (SVar "String.len") (SVar lVar))
                ]
                  ++ traceStmtExpr ctx (SStrI [SegStr "[trace] stage.enter ", SegExpr (SVar lVar)])
                  ++ [SBind rVar [] body']
                  ++ traceStmtExpr ctx (SStrI [SegStr "[trace] stage.exit ", SegExpr (SVar lVar)])
              )
              (SVar rVar)
        else pure (SBlock [SBind sVar [] (SApp (SVar "String.len") lbl')] body')
  SPerform isFwd eff op args ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs args $ \args' ->
      let hVar = M.findWithDefault ("$ef_missing." ++ eff) eff eEnv
          call = foldl' SApp (SProj (SVar hVar) [op]) args'
          verb = if isFwd then "forward " else "perform "
          wrapped = if S.member eff (lcExitingEffs ctx) then call else SApp (SVar "Ok") call
       in pure (if lcTracing ctx then SBlock (traceStmt ctx ("[trace] " ++ verb ++ displayName eff ++ "." ++ op)) wrapped else wrapped)
  SHandle arms body -> do
    let thisHasExit = any (exprHasExit . shBody) arms
    (hStmts, bodyEEnv) <- buildHandlers ctx thisHasExit True cEnv eEnv bs arms
    bodyRes <- lowerExitE ctx exitCbs False cEnv bodyEEnv bs body
    if thisHasExit
      then do
        vOk <- freshName "$eh_ok"
        vIn <- freshName "$eh_in"
        vOut <- freshName "$eh_out"
        pure $
          SBlock
            hStmts
            ( SCase
                bodyRes
                [ (PCon "Ok" [PVar vOk], SApp (SVar "Ok") (SVar vOk)),
                  (PCon "Err" [PCon "Ok" [PVar vIn]], SApp (SVar "Ok") (SVar vIn)),
                  (PCon "Err" [PCon "Err" [PVar vOut]], SApp (SVar "Err") (SVar vOut))
                ]
            )
      else pure (SBlock hStmts bodyRes)
  SWith False prov c body ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [prov] $ \[prov'] -> do
      v <- freshName "$ce_w"
      let cEnv' = M.insert c v cEnv
          bs' = S.insert v bs
      body' <- lowerExitE ctx exitCbs tagIn cEnv' eEnv bs' body
      let checkedProv =
            if M.member c (lcCoeffTypes ctx)
              then SApp (SVar (coeffectCheckName c)) prov'
              else prov'
      if lcTracing ctx
        then do
          rVar <- freshName "$ce_tr"
          pure $ SBlock (SBind v [] checkedProv : traceStmt ctx ("[trace] provide.enter " ++ redactedLabel c) ++ [SBind rVar [] body'] ++ traceStmt ctx ("[trace] provide.exit " ++ displayName c)) (SVar rVar)
        else pure (SBlock [SBind v [] checkedProv] body')
  SWith True prov c body ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [prov] $ \[prov'] -> do
      pVar <- freshName "$ce_p"
      eVar <- freshName "$ce_e"
      vVar <- freshName "$ce_v"
      wVar <- freshName "$ce_w"
      rVar <- freshName "$ce_r"
      exVar <- freshName "$ce_ex"
      okVar <- freshName "$ce_ok"
      reVar <- freshName "$ce_re"
      let cEnv' = M.insert c wVar cEnv
          bs' = bs `S.union` S.fromList [pVar, vVar, wVar]
      bodyRes <- lowerExitE ctx exitCbs tagIn cEnv' eEnv bs' body
      let checkedVal =
            if M.member c (lcCoeffTypes ctx)
              then SApp (SVar (coeffectCheckName c)) (SVar vVar)
              else SVar vVar
      -- Acquire -> run body -> ALWAYS release (even on handler exit)
      pure $
        SBlock
          (SBind pVar [] prov' : traceStmt ctx ("[trace] managed.acquire " ++ redactedLabel c))
          ( SCase
              (SApp (SProj (SVar pVar) ["acquire"]) (SVar "Unit"))
              [ (PCon "Err" [PVar eVar], SBlock (traceStmt ctx ("[trace] managed.acquire.err " ++ displayName c)) (SApp (SVar "Ok") (SApp (SVar "Err") (SVar eVar)))),
                ( PCon "Ok" [PVar vVar],
                  SBlock
                    ( [ SBind wVar [] checkedVal,
                        SBind rVar [] bodyRes
                      ]
                        ++ traceStmt ctx ("[trace] managed.release " ++ displayName c)
                    )
                    ( SCase
                        (SApp (SProj (SVar pVar) ["release"]) (SVar wVar))
                        [ ( PCon "Err" [PVar reVar],
                            SCase
                              (SVar rVar)
                              [ (PCon "Err" [PVar exVar], SApp (SVar "Err") (SVar exVar)),
                                (PCon "Ok" [PWild], SApp (SVar "Ok") (SApp (SVar "Err") (SVar reVar)))
                              ]
                          ),
                          ( PCon "Ok" [PWild],
                            SCase
                              (SVar rVar)
                              [ (PCon "Err" [PVar exVar], SApp (SVar "Err") (SVar exVar)),
                                (PCon "Ok" [PVar okVar], SApp (SVar "Ok") (SApp (SVar "Ok") (SVar okVar)))
                              ]
                          )
                        ]
                    )
                )
              ]
          )
  SBlock ss fin -> lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs ss fin
  SCase x arms ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [x] $ \[x'] -> do
      arms' <- mapM (\(p, e) -> (,) p <$> lowerExitE ctx exitCbs tagIn cEnv eEnv (bs `S.union` S.fromList (patVars p)) e) arms
      pure (SCase x' arms')
  SApp {} ->
    case flattenApp e0 of
      (SVar f, args)
        | Just ar <- M.lookup f exitCbs,
          length args == ar ->
            evalListExit ctx exitCbs tagIn cEnv eEnv bs args $ \args' ->
              pure (foldl' SApp (SVar f) args')
      (SVar fn, args)
        | S.notMember fn bs,
          Just effPs <- M.lookup fn (lcHofExitParams ctx),
          Just ar <- M.lookup fn (lcUserArities ctx),
          length args == ar,
          any (\i -> i < length args && cbArgMayExit ctx exitCbs bs (args !! i)) (S.toList effPs) ->
            let pTys = M.findWithDefault [] fn (lcSigParamTys ctx)
             in evalHofArgsExit ctx exitCbs tagIn cEnv eEnv bs effPs pTys (zip [0 :: Int ..] args) $ \args' ->
                  pure (foldl' SApp (applyHiddenFor ctx cEnv eEnv fn (fn ++ "$exit")) args')
      (SVar fn, args)
        | S.notMember fn bs,
          fnCanExit ctx fn,
          Just ar <- M.lookup fn (lcUserArities ctx),
          length args == ar ->
            evalListExit ctx exitCbs tagIn cEnv eEnv bs args $ \args' ->
              pure (foldl' SApp (applyHidden ctx cEnv eEnv fn) args')
      (h, args) ->
        evalListExit ctx exitCbs tagIn cEnv eEnv bs (h : args) $ \case
          (h' : args') -> pure (SApp (SVar "Ok") (foldl' SApp h' args'))
          [] -> pure (SApp (SVar "Ok") (SVar "Unit"))
  -- the right side runs only when the left one leaves the answer open
  SBin "and" a b ->
    lowerExitE ctx exitCbs tagIn cEnv eEnv bs (SCase a [(PCon "True" [], b), (PCon "False" [], SVar "False")])
  SBin "or" a b ->
    lowerExitE ctx exitCbs tagIn cEnv eEnv bs (SCase a [(PCon "True" [], SVar "True"), (PCon "False" [], b)])
  SBin op a b ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [a, b] $ \[a', b'] ->
      pure (SApp (SVar "Ok") (SBin op a' b'))
  SUnary op a ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [a] $ \[a'] ->
      pure (SApp (SVar "Ok") (SUnary op a'))
  SForce a ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [a] $ \[a'] ->
      pure (SApp (SVar "Ok") (SForce a'))
  SProj e fs ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs [e] $ \[e'] ->
      pure (SApp (SVar "Ok") (SProj e' fs))
  SRec fs ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs (map snd fs) $ \vs ->
      pure (SApp (SVar "Ok") (SRec (zip (map fst fs) vs)))
  SUpd m as ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs (m : map snd as) $ \case
      (m' : vs) -> pure (SApp (SVar "Ok") (SUpd m' (zip (map fst as) vs)))
      [] -> pure (SApp (SVar "Ok") m)
  STup es ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs es $ \es' ->
      pure (SApp (SVar "Ok") (STup es'))
  SList es ->
    evalListExit ctx exitCbs tagIn cEnv eEnv bs es $ \es' ->
      pure (SApp (SVar "Ok") (SList es'))
  SStrI segs ->
    let exprs = [e | SegExpr e <- segs]
     in evalListExit ctx exitCbs tagIn cEnv eEnv bs exprs $ \es' ->
          pure (SApp (SVar "Ok") (SStrI (rebuildSegs segs es')))
    where
      rebuildSegs [] _ = []
      rebuildSegs (SegStr s : r) es' = SegStr s : rebuildSegs r es'
      rebuildSegs (SegExpr _ : r) (e' : es') = SegExpr e' : rebuildSegs r es'
      rebuildSegs (SegExpr e : r) [] = SegExpr e : rebuildSegs r []
  other -> do
    e' <- lowerPureE ctx cEnv eEnv bs other
    pure (SApp (SVar "Ok") e')

lowerExitStmts :: LowerCtx -> M.Map Name Int -> Bool -> M.Map Name Name -> M.Map Name Name -> S.Set Name -> [SStmt] -> SExpr -> State Int SExpr
lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs [] fin = lowerExitE ctx exitCbs tagIn cEnv eEnv bs fin
lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs (SBind n [] rhs : rest) fin
  | exprMayExit ctx exitCbs bs rhs = do
      r <- lowerExitE ctx exitCbs tagIn cEnv eEnv bs rhs
      vErr <- freshName "$ex_e"
      cont <- lowerExitStmts ctx exitCbs tagIn cEnv eEnv (S.insert n bs) rest fin
      pure $
        SCase
          r
          [ (PCon "Err" [PVar vErr], SApp (SVar "Err") (SVar vErr)),
            (PCon "Ok" [PVar n], cont)
          ]
  | otherwise = do
      rhs' <- lowerPureE ctx cEnv eEnv (bindingScope bs n [] rhs) rhs
      cont <- lowerExitStmts ctx exitCbs tagIn cEnv eEnv (S.insert n bs) rest fin
      pure (SBlock [SBind n [] rhs'] cont)
-- what a guard falls through to answers as the body around it does, and every
-- use of it is a call
lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs (SBind n ps rhs : rest) fin | isFallthrough n = do
  let bs1 = S.insert n bs
  rhs' <- lowerExitE ctx exitCbs tagIn cEnv eEnv (bs1 `S.union` S.fromList ps) rhs
  cont <- lowerExitStmts ctx (M.insert n (length ps) exitCbs) tagIn cEnv eEnv bs1 rest fin
  pure (SBlock [SBind n ps rhs'] cont)
lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs (SBind n ps rhs : rest) fin = do
  let bs1 = S.insert n bs
  rhs' <- lowerPureE ctx cEnv eEnv (bs1 `S.union` S.fromList ps) rhs
  cont <- lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs1 rest fin
  pure (SBlock [SBind n ps rhs'] cont)
lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs (SBindPat p rhs : rest) fin
  | exprMayExit ctx exitCbs bs rhs = do
      r <- lowerExitE ctx exitCbs tagIn cEnv eEnv bs rhs
      vErr <- freshName "$ex_e"
      cont <- lowerExitStmts ctx exitCbs tagIn cEnv eEnv (bs `S.union` S.fromList (patVars p)) rest fin
      pure $
        SCase
          r
          [ (PCon "Err" [PVar vErr], SApp (SVar "Err") (SVar vErr)),
            (PCon "Ok" [p], cont)
          ]
  | otherwise = do
      rhs' <- lowerPureE ctx cEnv eEnv bs rhs
      cont <- lowerExitStmts ctx exitCbs tagIn cEnv eEnv (bs `S.union` S.fromList (patVars p)) rest fin
      pure (SBlock [SBindPat p rhs'] cont)
lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs (SUnit rhs : rest) fin
  | exprMayExit ctx exitCbs bs rhs = do
      r <- lowerExitE ctx exitCbs tagIn cEnv eEnv bs rhs
      vErr <- freshName "$ex_e"
      cont <- lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs rest fin
      pure $
        SCase
          r
          [ (PCon "Err" [PVar vErr], SApp (SVar "Err") (SVar vErr)),
            (PCon "Ok" [PWild], cont)
          ]
  | otherwise = do
      rhs' <- lowerPureE ctx cEnv eEnv bs rhs
      cont <- lowerExitStmts ctx exitCbs tagIn cEnv eEnv bs rest fin
      pure (SBlock [SUnit rhs'] cont)
