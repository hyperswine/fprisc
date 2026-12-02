{-# LANGUAGE LambdaCase #-}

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
--   4. Scope-aware checking for `get C` and `with [managed] prov as C in { body }`:
--      - Every `get C` and every call to a coeffect-requiring function must have
--        `C` in scope (via the enclosing function's `| coeffect` or an enclosing
--        `with ... as C in { ... }`), in both checked and unchecked functions.
--      - Locally providing `C` via `with` removes `C` from the outward contract
--        of the `with` body, while `prov`'s own requirements propagate outward.
--   5. Hidden context-argument lowering (`lowerCoeffects`):
--      - Functions declaring `| coeffect C1, ..., Ck` gain k hidden leading
--        parameters typed by each `TCoeffect` declaration (canonical sorted order).
--      - `get C` lowers to the active hidden variable for `C`.
--      - References to coeffectful functions lower to partial/saturated
--        applications supplying the active hidden variables.
--      - `with prov as C in { body }` binds a type-checked local variable.
--      - `with managed prov as C in { body }` acquires (`prov.acquire Unit`),
--        skips `body` on `Err`, runs `body` with `C` bound, and always runs
--        `prov.release v` afterwards (releasing nested outer resources in reverse
--        acquisition order if an inner acquisition fails).
--   6. Startup requirement reporting (`formatRequirementsReport`) for `sol --requirements`.
module Effects
  ( EffectContract (..),
    EffectResult (..),
    checkEffects,
    lowerCoeffects,
    formatRequirementsReport,
    effectContracts,
    declaredCoeffects,
    declaredEffects,
  )
where

import Control.Monad.State.Strict (State, evalState, get, put)
import Core.Syntax (Name)
import Data.List (foldl', intercalate, isPrefixOf, nub, sort)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Diagnostic.Syntax
  ( Diagnostic,
    DiagnosticCode (EffectError),
    aboutDefinition,
    diagnostic,
    diagnosticBody,
    inDefinition,
  )
import Frontend.Syntax
  ( SExpr (..),
    SGuard (..),
    SPat (..),
    SStmt (..),
    STop (..),
    Seg (..),
    Ty (..),
  )
import Frontend.Traverse (patVars)

data EffectContract = EffectContract
  { ecCoeffects :: S.Set Name,
    ecEffects :: S.Set Name,
    ecPure :: Bool,
    ecChecked :: Bool
  }
  deriving (Eq, Show)

data EffectResult = EffectResult
  { effectDiagnostics :: [Diagnostic],
    effectContractsMap :: M.Map Name EffectContract,
    effectDeclaredCoeffects :: M.Map Name Ty,
    effectDeclaredEffects :: M.Map Name [(Name, Ty)]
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
          effs = S.fromList [e | Just ("$effect", SVar e) <- pres]
          isPure = any (\case Just ("$pure", _) -> True; _ -> False) pres
          checked = isPure || not (S.null coeffs) || not (S.null effs)
       in EffectContract coeffs effs isPure checked
    mergeContract a b =
      EffectContract
        { ecCoeffects = ecCoeffects a `S.union` ecCoeffects b,
          ecEffects = ecEffects a `S.union` ecEffects b,
          ecPure = ecPure a || ecPure b,
          ecChecked = ecChecked a || ecChecked b
        }

-- An occurrence inside a binding body, paired with the set of coeffects
-- locally provided by enclosing `with ... as C in { ... }` expressions.
data Site
  = SiteRef (S.Set Name) Name
  | SiteGet (S.Set Name) Name
  | SiteWith Name
  deriving (Eq, Show)

checkEffects :: S.Set Name -> [STop] -> EffectResult
checkEffects impurePrims tops =
  EffectResult
    { effectDiagnostics = declErrs ++ sigErrs ++ bodyErrs,
      effectContractsMap = contracts,
      effectDeclaredCoeffects = coeffMap,
      effectDeclaredEffects = effMap
    }
  where
    coeffDecls = [(n, t) | TCoeffect n t <- tops]
    effDecls = [(n, ops) | TEffect n ops <- tops]
    coeffMap = M.fromList coeffDecls
    effMap = M.fromList effDecls
    contracts = effectContracts tops

    -- 1. Declaration diagnostics
    dupCoeffErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing ("duplicate coeffect declaration '" ++ displayName n ++ "'"))
        | n <- duplicates (map fst coeffDecls)
      ]
    dupEffErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing ("duplicate effect declaration '" ++ displayName n ++ "'"))
        | n <- duplicates (map fst effDecls)
      ]
    bothErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing ("'" ++ displayName n ++ "' is declared as both a coeffect and an effect"))
        | n <- S.toList (S.intersection (M.keysSet coeffMap) (M.keysSet effMap))
      ]
    dupOpErrs =
      [ aboutDefinition n (diagnostic EffectError Nothing ("effect '" ++ displayName n ++ "' declares duplicate operation '" ++ op ++ "'"))
        | (n, ops) <- effDecls,
          op <- duplicates (map fst ops)
      ]
    declErrs = dupCoeffErrs ++ dupEffErrs ++ bothErrs ++ dupOpErrs

    -- 2. Signature clause diagnostics
    sigErrs = concatMap checkSig tops
    checkSig (TSig fn _ pres) =
      let coeffs = [c | Just ("$coeffect", SVar c) <- pres]
          effs = [e | Just ("$effect", SVar e) <- pres]
          isPure = any (\case Just ("$pure", _) -> True; _ -> False) pres
          pureConflict =
            [ inDefinition fn (diagnostic EffectError Nothing "signature cannot declare both '| pure' and coeffect/effect clauses")
              | isPure && (not (null coeffs) || not (null effs))
            ]
          badCoeffs =
            [ inDefinition fn (diagnostic EffectError Nothing (unknownCoeffectMsg c))
              | c <- nub coeffs,
                M.notMember c coeffMap
            ]
          badEffs =
            [ inDefinition fn (diagnostic EffectError Nothing msg)
              | e <- nub effs,
                M.notMember e effMap,
                let msg =
                      if M.member e coeffMap
                        then "'" ++ displayName e ++ "' is a coeffect, not an effect"
                        else "unknown effect '" ++ displayName e ++ "'"
            ]
       in pureConflict ++ badCoeffs ++ badEffs
    checkSig _ = []

    unknownCoeffectMsg c =
      if M.member c effMap
        then "'" ++ displayName c ++ "' is an effect, not a coeffect"
        else "unknown coeffect '" ++ displayName c ++ "'"

    -- 3. Scope-aware site collection for every top-level binding and eval
    siteMap :: M.Map Name [Site]
    siteMap =
      M.map nub $
        M.fromListWith (++)
          ( [ (fn, clauseSites ps gs body)
              | TBind fn ps gs body <- tops
            ]
              ++ [ ("main", exprSites S.empty S.empty e)
                   | TEval e <- tops
                 ]
          )

    -- Plain call-graph edges for walking through unchecked helpers
    -- (excluding coeffects locally provided inside the unchecked helper)
    helperSites :: M.Map Name [Site]
    helperSites = siteMap

    bodyErrs =
      concat
        [ checkFunction fn (M.lookup fn contracts) sites
          | (fn, sites) <- M.toList siteMap
        ]

    checkFunction :: Name -> Maybe EffectContract -> [Site] -> [Diagnostic]
    checkFunction fn mContract sites =
      let (isChecked, isPure, baseC, allowedE) = case mContract of
            Just c -> (True, ecPure c, ecCoeffects c, ecEffects c)
            Nothing -> (False, False, S.empty, S.empty)
          -- Direct `get` and `with` checks inside `fn`
          localErrs = concatMap (checkLocal baseC isPure) sites
          -- Transitive call checks (walking through unchecked helpers)
          seeds = [(Nothing, prov, target) | SiteRef prov target <- sites]
          callErrs = bfs baseC isChecked isPure allowedE (S.singleton (fn, S.empty)) seeds
       in nub (localErrs ++ callErrs)
      where
        checkLocal baseC isPure = \case
          SiteWith c
            | M.notMember c coeffMap ->
                [inDefinition fn (diagnostic EffectError Nothing (unknownCoeffectMsg c))]
            | otherwise -> []
          SiteGet prov c
            | M.notMember c coeffMap ->
                [inDefinition fn (diagnostic EffectError Nothing (unknownCoeffectMsg c))]
            | S.notMember c (baseC `S.union` prov) ->
                let msg =
                      if isPure
                        then "function declared '| pure' cannot access coeffect '" ++ displayName c ++ "' (not provided in scope)"
                        else "coeffect '" ++ displayName c ++ "' is not in scope (declare '| coeffect " ++ displayName c ++ "' or provide it with 'with ... as " ++ displayName c ++ " in { ... }')"
                 in [inDefinition fn (diagnostic EffectError Nothing msg)]
            | otherwise -> []
          SiteRef _ _ -> []

        bfs _ _ _ _ _ [] = []
        bfs baseC isChecked isPure allowedE seen ((via, prov, target) : rest)
          | S.member (target, prov) seen = bfs baseC isChecked isPure allowedE seen rest
          -- Checked callee: inspect its declared contract and stop here
          | Just calleeC <- M.lookup target contracts =
              let availC = baseC `S.union` prov
                  missingC = S.toList (ecCoeffects calleeC `S.difference` availC)
                  missingE =
                    if isChecked
                      then S.toList (ecEffects calleeC `S.difference` allowedE)
                      else []
                  cErrs =
                    [ inDefinition fn (diagnostic EffectError Nothing (mkMissing "coeffect" c target via isPure))
                      | c <- missingC
                    ]
                  eErrs =
                    [ inDefinition fn (diagnostic EffectError Nothing (mkMissing "effect" e target via isPure))
                      | e <- missingE
                    ]
               in cErrs ++ eErrs ++ bfs baseC isChecked isPure allowedE (S.insert (target, prov) seen) rest
          -- Impure primitive: forbidden inside `| pure`
          | S.member target impurePrims =
              let pErrs =
                    [ inDefinition fn (diagnostic EffectError Nothing (mkImpure target via))
                      | isPure
                    ]
               in pErrs ++ bfs baseC isChecked isPure allowedE (S.insert (target, prov) seen) rest
          -- Unchecked helper with a body: walk through it so checked callers
          -- cannot launder effects or impure primitives through it
          | isChecked, Just nextSites <- M.lookup target helperSites =
              let nextVia = Just (maybe target id via)
                  -- Note: an unchecked helper cannot receive hidden coeffects
                  -- from its caller, so only coeffects provided *inside* the
                  -- helper itself satisfy calls inside it.
                  nextSeeds = [(nextVia, p', nxt) | SiteRef p' nxt <- nextSites]
               in bfs baseC isChecked isPure allowedE (S.insert (target, prov) seen) (rest ++ nextSeeds)
          | otherwise = bfs baseC isChecked isPure allowedE (S.insert (target, prov) seen) rest

        mkMissing kind cap callee via pureFn =
          let loc = case via of
                Nothing -> "required by '" ++ displayName callee ++ "'"
                Just v -> "required by '" ++ displayName callee ++ "' via '" ++ displayName v ++ "'"
           in if pureFn
                then "function declared '| pure' cannot require " ++ kind ++ " '" ++ displayName cap ++ "' (" ++ loc ++ ")"
                else "missing " ++ kind ++ " '" ++ displayName cap ++ "' (" ++ loc ++ ")"

        mkImpure prim via =
          case via of
            Nothing -> "function declared '| pure' cannot call impure primitive '" ++ displayName prim ++ "'"
            Just v -> "function declared '| pure' cannot reach impure primitive '" ++ displayName prim ++ "' via '" ++ displayName v ++ "'"

--------------------------------------------------------------------------------
-- Milestone 2: Hidden context-argument lowering for coeffects
--------------------------------------------------------------------------------

coeffectCheckName :: Name -> Name
coeffectCheckName c = "$ce_check." ++ c

orderedCoeffects :: EffectContract -> [Name]
orderedCoeffects = sort . S.toList . ecCoeffects

-- Lower `SGet` and `SWith`, prepend hidden coeffect parameters to signatures
-- and definitions of coeffectful functions, and pass active hidden coeffect
-- arguments at every call/reference site.
--
-- `emitHelpers` should be True for the merged/root unit and False for
-- imported units so `$ce_check.<C>` helper definitions have one owner.
lowerCoeffects :: EffectResult -> Bool -> [STop] -> [STop]
lowerCoeffects res emitHelpers tops =
  evalState (concat <$> mapM lowerTop tops) 0
  where
    coeffTypes = effectDeclaredCoeffects res
    contracts = effectContractsMap res

    coeffectsOf :: Name -> [Name]
    coeffectsOf fn = maybe [] orderedCoeffects (M.lookup fn contracts)

    fresh :: String -> State Int Name
    fresh prefix = do
      i <- get
      put (i + 1)
      pure (prefix ++ show i)

    lowerTop :: STop -> State Int [STop]
    lowerTop = \case
      t@(TCoeffect c ty)
        | emitHelpers ->
            let h = coeffectCheckName c
             in pure
                  [ t,
                    TSig h ([ty], ty) [],
                    TBind h [PVar "$ce_x"] [] (SVar "$ce_x")
                  ]
        | otherwise -> pure [t]
      TSig fn (as, r) pres ->
        let cs = coeffectsOf fn
            k = length cs
         in if k == 0
              then pure [TSig fn (as, r) pres]
              else
                let cTys = [M.findWithDefault TOther c coeffTypes | c <- cs]
                    (paramPres, markers) = splitPres pres
                    shiftedParamPres = map (fmap (\(v, e) -> (v, shiftArgRefs k e))) paramPres
                    pres' = replicate k Nothing ++ shiftedParamPres ++ markers
                 in pure [TSig fn (cTys ++ as, r) pres']
      TBind fn ps gs body ->
        let cs = coeffectsOf fn
            hNames = ["$ce." ++ show i | (i, _) <- zip [0 :: Int ..] cs]
            env0 = M.fromList (zip cs hNames)
            bound0 = S.fromList (hNames ++ concatMap patVars ps)
         in do
              (gs', bound1) <- lowerGuards env0 bound0 gs
              body' <- lowerE env0 bound1 body
              pure [TBind fn (map PVar hNames ++ ps) gs' body']
      TEval e -> do
        e' <- lowerE M.empty S.empty e
        pure [TEval e']
      t -> pure [t]

    -- Separate per-param preconditions from trailing reserved `$...` markers.
    splitPres :: [Maybe (Name, SExpr)] -> ([Maybe (Name, SExpr)], [Maybe (Name, SExpr)])
    splitPres = foldr step ([], [])
      where
        step entry@(Just ('$' : _, _)) (ps, ms) = (ps, entry : ms)
        step entry (ps, ms) = (entry : ps, ms)

    -- Shift `$argJ.name` references in parameter preconditions by `+k` when
    -- `k` hidden coeffect parameters are prepended.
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
          e -> e

    lowerGuards :: M.Map Name Name -> S.Set Name -> [SGuard] -> State Int ([SGuard], S.Set Name)
    lowerGuards _ bs [] = pure ([], bs)
    lowerGuards env bs (GBool e : rest) = do
      e' <- lowerE env bs e
      (rest', bs') <- lowerGuards env bs rest
      pure (GBool e' : rest', bs')
    lowerGuards env bs (GPat p e : rest) = do
      e' <- lowerE env bs e
      let bs1 = bs `S.union` S.fromList (patVars p)
      (rest', bs') <- lowerGuards env bs1 rest
      pure (GPat p e' : rest', bs')

    lowerE :: M.Map Name Name -> S.Set Name -> SExpr -> State Int SExpr
    lowerE env bs = \case
      SMark o e -> SMark o <$> lowerE env bs e
      SGet c ->
        case M.lookup c env of
          Just v -> pure (SVar v)
          Nothing -> pure (SVar ("$ce_missing." ++ c))
      SWith False prov c body -> do
        prov' <- lowerE env bs prov
        v <- fresh "$ce_w"
        let env' = M.insert c v env
            bs' = S.insert v bs
        body' <- lowerE env' bs' body
        let checkedProv =
              if M.member c coeffTypes
                then SApp (SVar (coeffectCheckName c)) prov'
                else prov'
        pure (SBlock [SBind v [] checkedProv] body')
      SWith True prov c body -> do
        prov' <- lowerE env bs prov
        pVar <- fresh "$ce_p"
        eVar <- fresh "$ce_e"
        vVar <- fresh "$ce_v"
        wVar <- fresh "$ce_w"
        rVar <- fresh "$ce_r"
        reVar <- fresh "$ce_re"
        let env' = M.insert c wVar env
            bs' = bs `S.union` S.fromList [pVar, vVar, wVar]
        body' <- lowerE env' bs' body
        let checkedVal =
              if M.member c coeffTypes
                then SApp (SVar (coeffectCheckName c)) (SVar vVar)
                else SVar vVar
        pure $
          SBlock
            [SBind pVar [] prov']
            ( SCase
                (SApp (SProj (SVar pVar) ["acquire"]) (SVar "Unit"))
                [ (PCon "Err" [PVar eVar], SApp (SVar "Err") (SVar eVar)),
                  ( PCon "Ok" [PVar vVar],
                    SBlock
                      [ SBind wVar [] checkedVal,
                        SBind rVar [] body'
                      ]
                      ( SCase
                          (SApp (SProj (SVar pVar) ["release"]) (SVar wVar))
                          [ (PCon "Err" [PVar reVar], SApp (SVar "Err") (SVar reVar)),
                            (PCon "Ok" [PWild], SApp (SVar "Ok") (SVar rVar))
                          ]
                      )
                  )
                ]
            )
      SVar fn
        | S.notMember fn bs,
          let cs = coeffectsOf fn,
          not (null cs) ->
            let args = [SVar (M.findWithDefault ("$ce_missing." ++ c) c env) | c <- cs]
             in pure (foldl' SApp (SVar fn) args)
        | otherwise -> pure (SVar fn)
      SApp a b -> SApp <$> lowerE env bs a <*> lowerE env bs b
      SLam ps e -> SLam ps <$> lowerE env (bs `S.union` S.fromList ps) e
      SBlock ss e -> do
        (ss', bs') <- lowerStmts env bs ss
        e' <- lowerE env bs' e
        pure (SBlock ss' e')
      SCase x arms -> do
        x' <- lowerE env bs x
        arms' <- mapM (\(p, e) -> (,) p <$> lowerE env (bs `S.union` S.fromList (patVars p)) e) arms
        pure (SCase x' arms')
      SBin op a b -> SBin op <$> lowerE env bs a <*> lowerE env bs b
      SUnary op a -> SUnary op <$> lowerE env bs a
      SProj e fs -> (\e' -> SProj e' fs) <$> lowerE env bs e
      SRec fs -> SRec <$> mapM (\(k, e) -> (,) k <$> lowerE env bs e) fs
      SUpd m as -> SUpd <$> lowerE env bs m <*> mapM (\(p, e) -> (,) p <$> lowerE env bs e) as
      STup es -> STup <$> mapM (lowerE env bs) es
      SList es -> SList <$> mapM (lowerE env bs) es
      SStrI segs -> SStrI <$> mapM lowerSeg segs
      SInt i -> pure (SInt i)
      where
        lowerSeg (SegExpr e) = SegExpr <$> lowerE env bs e
        lowerSeg s = pure s

    lowerStmts :: M.Map Name Name -> S.Set Name -> [SStmt] -> State Int ([SStmt], S.Set Name)
    lowerStmts _ bs [] = pure ([], bs)
    lowerStmts env bs (SBind n ps e : rest) = do
      let bs1 = S.insert n bs
      e' <- lowerE env (bs1 `S.union` S.fromList ps) e
      (rest', bs2) <- lowerStmts env bs1 rest
      pure (SBind n ps e' : rest', bs2)
    lowerStmts env bs (SBindPat p e : rest) = do
      e' <- lowerE env bs e
      let bs1 = bs `S.union` S.fromList (patVars p)
      (rest', bs2) <- lowerStmts env bs1 rest
      pure (SBindPat p e' : rest', bs2)
    lowerStmts env bs (SUnit e : rest) = do
      e' <- lowerE env bs e
      (rest', bs2) <- lowerStmts env bs rest
      pure (SUnit e' : rest', bs2)

--------------------------------------------------------------------------------
-- Startup requirements report (`sol --requirements`)
--------------------------------------------------------------------------------

formatRequirementsReport :: FilePath -> EffectResult -> [STop] -> String
formatRequirementsReport path res tops =
  unlines $
    ["Requirements for " ++ path ++ ":"]
      ++ coeffSection
      ++ effSection
      ++ contractSection
      ++ statusSection
  where
    coeffs = M.toList (effectDeclaredCoeffects res)
    effs = M.toList (effectDeclaredEffects res)
    contracts = M.toList (effectContractsMap res)
    providedAtTop =
      nub
        [ (c, managed)
          | t <- tops,
            (c, managed) <- topProvides t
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
            : [ "    - " ++ displayName n ++ " { " ++ intercalate ", " [op ++ " : " ++ renderTy t | (op, t) <- ops] ++ " }"
                | (n, ops) <- effs
              ]
    contractSection =
      if null contracts
        then []
        else
          "  Checked functions:"
            : [ "    - " ++ displayName fn ++ renderContract c
                | (fn, c) <- contracts
              ]
    renderContract c
      | ecPure c = " | pure"
      | otherwise =
          (if S.null (ecCoeffects c) then "" else " | coeffect " ++ intercalate ", " (map displayName (sort (S.toList (ecCoeffects c)))))
            ++ (if S.null (ecEffects c) then "" else " | effect " ++ intercalate ", " (map displayName (sort (S.toList (ecEffects c)))))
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
      SApp a b -> exprProvides a ++ exprProvides b
      SLam _ e -> exprProvides e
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

renderTy :: Ty -> String
renderTy = \case
  TCon n [] -> displayName n
  TCon n ts -> displayName n ++ " " ++ unwords (map renderAtom ts)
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

displayName :: Name -> String
displayName n =
  case break (== '@') n of
    (base, '@' : h) | not (null h) -> base ++ "@" ++ take 8 h
    _ -> n

clauseSites :: [SPat] -> [SGuard] -> SExpr -> [Site]
clauseSites ps gs body =
  let b0 = S.fromList (concatMap patVars ps)
      (gSites, b1) = foldl' stepGuard ([], b0) gs
   in gSites ++ exprSites S.empty b1 body
  where
    stepGuard (acc, bs) = \case
      GBool e -> (acc ++ exprSites S.empty bs e, bs)
      GPat p e -> (acc ++ exprSites S.empty bs e, bs `S.union` S.fromList (patVars p))

exprSites :: S.Set Name -> S.Set Name -> SExpr -> [Site]
exprSites prov bs = \case
  SMark _ e -> exprSites prov bs e
  SVar v -> [SiteRef prov v | S.notMember v bs]
  SGet c -> [SiteGet prov c]
  SWith _ p c b -> SiteWith c : exprSites prov bs p ++ exprSites (S.insert c prov) bs b
  SApp a b -> exprSites prov bs a ++ exprSites prov bs b
  SLam ps e -> exprSites prov (bs `S.union` S.fromList ps) e
  SBlock ss e ->
    let (rs, bs') = stmtsSites prov bs ss
     in rs ++ exprSites prov bs' e
  SCase x arms ->
    exprSites prov bs x
      ++ concat [exprSites prov (bs `S.union` S.fromList (patVars p)) e | (p, e) <- arms]
  SBin op a b -> [SiteRef prov op | S.notMember op bs] ++ exprSites prov bs a ++ exprSites prov bs b
  SUnary op a -> [SiteRef prov op | S.notMember op bs] ++ exprSites prov bs a
  SProj e _ -> exprSites prov bs e
  SRec fs -> concatMap (exprSites prov bs . snd) fs
  SUpd m as -> exprSites prov bs m ++ concatMap (exprSites prov bs . snd) as
  STup es -> concatMap (exprSites prov bs) es
  SList es -> concatMap (exprSites prov bs) es
  SStrI segs -> concat [exprSites prov bs e | SegExpr e <- segs]
  SInt _ -> []

stmtsSites :: S.Set Name -> S.Set Name -> [SStmt] -> ([Site], S.Set Name)
stmtsSites _ bs [] = ([], bs)
stmtsSites prov bs (SBind n ps e : rest) =
  let bs1 = S.insert n bs
      rs1 = exprSites prov (bs1 `S.union` S.fromList ps) e
      (rs2, bs2) = stmtsSites prov bs1 rest
   in (rs1 ++ rs2, bs2)
stmtsSites prov bs (SBindPat p e : rest) =
  let rs1 = exprSites prov bs e
      bs1 = bs `S.union` S.fromList (patVars p)
      (rs2, bs2) = stmtsSites prov bs1 rest
   in (rs1 ++ rs2, bs2)
stmtsSites prov bs (SUnit e : rest) =
  let rs1 = exprSites prov bs e
      (rs2, bs2) = stmtsSites prov bs rest
   in (rs1 ++ rs2, bs2)
