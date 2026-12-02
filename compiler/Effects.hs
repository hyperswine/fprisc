{-# LANGUAGE LambdaCase #-}

-- Static checking for restricted coeffects, algebraic effects, and explicit
-- purity contracts (docs/2026-12-02-EFFECTS-PROPOSAL.md, Milestone 1).
--
-- Checks:
--   1. Duplicate `coeffect`/`effect` declarations, name collisions between
--      coeffects and effects, and duplicate operations within an `effect`.
--   2. Unknown or misclassified coeffect/effect names in signature clauses,
--      and conflicting `| pure` alongside non-empty `| coeffect`/`| effect`.
--   3. Transitive static contract verification for every checked function
--      (declaring `| coeffect`, `| effect`, or `| pure`):
--      - Missing coeffect or effect requirements from direct or transitive
--        calls (walking through unchecked helpers so helpers cannot launder
--        obligations).
--      - Conservative `| pure` enforcement: rejects calls to impure primitives,
--        coeffectful/effectful functions, or unchecked helpers that reach them.
--
-- Unchecked functions (no `| coeffect`, `| effect`, or `| pure` clause) are
-- accepted without diagnostics for gradual adoption.
module Effects
  ( EffectContract (..),
    EffectResult (..),
    checkEffects,
    effectContracts,
    declaredCoeffects,
    declaredEffects,
  )
where

import Core.Syntax (Name)
import Data.List (foldl', intercalate, nub, sort)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Diagnostic.Syntax
  ( Diagnostic,
    DiagnosticCode (EffectError),
    aboutDefinition,
    diagnostic,
    inDefinition,
  )
import Frontend.Syntax
  ( SExpr (..),
    SGuard (..),
    SPat (..),
    SStmt (..),
    STop (..),
    Seg (..),
    Ty,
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
            [ inDefinition fn (diagnostic EffectError Nothing msg)
              | c <- nub coeffs,
                M.notMember c coeffMap,
                let msg =
                      if M.member c effMap
                        then "'" ++ displayName c ++ "' is an effect, not a coeffect"
                        else "unknown coeffect '" ++ displayName c ++ "'"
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

    -- 3. Call-graph construction (all top-level bindings, grouped by name)
    callGraph :: M.Map Name [Name]
    callGraph =
      M.map nub $
        M.fromListWith (++)
          [ (fn, clauseRefs ps gs body)
            | TBind fn ps gs body <- tops
          ]

    -- Verify every checked function that has a body
    bodyErrs =
      concat
        [ checkFunction fn contract
          | (fn, contract) <- M.toList contracts,
            M.member fn callGraph
        ]

    checkFunction :: Name -> EffectContract -> [Diagnostic]
    checkFunction fn contract =
      let direct = M.findWithDefault [] fn callGraph
          seeds = [(Nothing, c) | c <- direct]
       in nub (bfs (S.singleton fn) seeds)
      where
        allowedC = ecCoeffects contract
        allowedE = ecEffects contract
        isPure = ecPure contract

        bfs _ [] = []
        bfs seen ((via, target) : rest)
          | S.member target seen = bfs seen rest
          -- Checked callee: inspect its declared contract and stop here
          -- (checked callees are verified independently against their own bodies).
          | Just calleeC <- M.lookup target contracts =
              let missingC = S.toList (ecCoeffects calleeC `S.difference` allowedC)
                  missingE = S.toList (ecEffects calleeC `S.difference` allowedE)
                  cErrs =
                    [ inDefinition fn (diagnostic EffectError Nothing (mkMissing "coeffect" c target via isPure))
                      | c <- missingC
                    ]
                  eErrs =
                    [ inDefinition fn (diagnostic EffectError Nothing (mkMissing "effect" e target via isPure))
                      | e <- missingE
                    ]
               in cErrs ++ eErrs ++ bfs (S.insert target seen) rest
          -- Impure primitive: forbidden inside `| pure`.
          | S.member target impurePrims =
              let pErrs =
                    [ inDefinition fn (diagnostic EffectError Nothing (mkImpure target via))
                      | isPure
                    ]
               in pErrs ++ bfs (S.insert target seen) rest
          -- Unchecked helper with a body: walk through it so helpers cannot
          -- launder coeffects, effects, or impure primitives.
          | Just nextCalls <- M.lookup target callGraph =
              let nextVia = Just (maybe target id via)
                  nextSeeds = [(nextVia, nxt) | nxt <- nextCalls]
               in bfs (S.insert target seen) (rest ++ nextSeeds)
          | otherwise = bfs (S.insert target seen) rest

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

duplicates :: Ord a => [a] -> [a]
duplicates xs =
  sort [x | (x, n) <- M.toList (M.fromListWith (+) [(a, 1 :: Int) | a <- xs]), n > 1]

-- Strip `@<hash>` module suffixes for clearer diagnostics while keeping
-- distinct module qualifiers readable when needed.
displayName :: Name -> String
displayName n =
  case break (== '@') n of
    (base, '@' : h) | not (null h) -> base ++ "@" ++ take 8 h
    _ -> n

clauseRefs :: [SPat] -> [SGuard] -> SExpr -> [Name]
clauseRefs ps gs body =
  let b0 = S.fromList (concatMap patVars ps)
      (gRefs, b1) = foldl' stepGuard ([], b0) gs
   in gRefs ++ exprRefs b1 body
  where
    stepGuard (acc, bs) = \case
      GBool e -> (acc ++ exprRefs bs e, bs)
      GPat p e -> (acc ++ exprRefs bs e, bs `S.union` S.fromList (patVars p))

exprRefs :: S.Set Name -> SExpr -> [Name]
exprRefs bs = \case
  SMark _ e -> exprRefs bs e
  SVar v -> [v | S.notMember v bs]
  SApp a b -> exprRefs bs a ++ exprRefs bs b
  SLam ps e -> exprRefs (bs `S.union` S.fromList ps) e
  SBlock ss e ->
    let (rs, bs') = stmtsRefs bs ss
     in rs ++ exprRefs bs' e
  SCase x arms ->
    exprRefs bs x
      ++ concat [exprRefs (bs `S.union` S.fromList (patVars p)) e | (p, e) <- arms]
  SBin op a b -> [op | S.notMember op bs] ++ exprRefs bs a ++ exprRefs bs b
  SUnary op a -> [op | S.notMember op bs] ++ exprRefs bs a
  SProj e _ -> exprRefs bs e
  SRec fs -> concatMap (exprRefs bs . snd) fs
  SUpd m as -> exprRefs bs m ++ concatMap (exprRefs bs . snd) as
  STup es -> concatMap (exprRefs bs) es
  SList es -> concatMap (exprRefs bs) es
  SStrI segs -> concat [exprRefs bs e | SegExpr e <- segs]
  SInt _ -> []

stmtsRefs :: S.Set Name -> [SStmt] -> ([Name], S.Set Name)
stmtsRefs bs [] = ([], bs)
stmtsRefs bs (SBind n ps e : rest) =
  let bs1 = S.insert n bs
      rs1 = exprRefs (bs1 `S.union` S.fromList ps) e
      (rs2, bs2) = stmtsRefs bs1 rest
   in (rs1 ++ rs2, bs2)
stmtsRefs bs (SBindPat p e : rest) =
  let rs1 = exprRefs bs e
      bs1 = bs `S.union` S.fromList (patVars p)
      (rs2, bs2) = stmtsRefs bs1 rest
   in (rs1 ++ rs2, bs2)
stmtsRefs bs (SUnit e : rest) =
  let rs1 = exprRefs bs e
      (rs2, bs2) = stmtsRefs bs rest
   in (rs1 ++ rs2, bs2)
