{-# LANGUAGE LambdaCase #-}

-- Productivity.hs — CoType declaration validation and guarded corecursion
-- productivity checking, shared by both native FP-RISC and Sol.
--
-- P2 + P3 scope:
--   * Validate CoType declarations on resolved types across module boundaries:
--     allow regular self-references under `Inf` (with tuples and function
--     results along that path); reject strict recursive fields, negative
--     occurrences (function arguments), unknown type wrappers, irregular
--     self-references, and mutually recursive CoType declarations.
--   * Check direct and mutually recursive guarded producers (any recursive SCC
--     whose members all declare explicit signatures returning a valid CoType):
--     - Track guardedness through returned CoType constructors, including
--       nested returned constructors, and through handler-result paths
--       (function results and tuples leading to a syntactic `delay` in a
--       declared `Inf` recursive field).
--     - Every reference to any SCC member must be a saturated call in result
--       position (unguarded forwarding or guarded inside a delayed recursive
--       field). Strict bindings, guards, scrutinees, ordinary arguments,
--       immediate forces, helper-wrapped calls, and partial/escaping
--       references are rejected.
--     - Accept the SCC iff removing all proven guarded edges leaves an acyclic
--       call graph (rejecting any unguarded self-loop or unguarded subcycle).
--   * Verified productive functions are removed from `recursive0` in Safety
--     without entering `safetyMeasures` (productivity alone never yields a
--     WCET, work, or memory bound).
module Productivity
  ( ProductivityResult (..),
    checkProductivity,
  )
where

import Core.Syntax (Name)
import Data.Graph (SCC (..), stronglyConnComp)
import Data.List (intercalate, nub)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Diagnostic.Syntax as Diagnostic
import Frontend.Syntax
import Frontend.Traverse (bindingScope, patVars, unmark)

data ProductivityResult = ProductivityResult
  { prodVerified :: S.Set Name,
    prodDeclErrors :: [Diagnostic.Diagnostic],
    prodRejectReasons :: M.Map Name String
  }

-- Shape of recursive `Inf (CoType ...)` positions inside a CoType constructor
-- field (direct `Inf`, function results, tuples, or nested combinations).
data RecPath
  = PathNone
  | PathInf
  | PathArrow RecPath
  | PathTuple [RecPath]
  deriving (Eq, Show)

checkProductivity ::
  [STop] ->
  [SCC Name] ->
  (Name -> [([SPat], [SGuard], SExpr)]) ->
  (Name -> [Name]) ->
  S.Set Name ->
  ProductivityResult
checkProductivity tops sccs clausesOf callsOf skipNames =
  ProductivityResult verified declErrs rejectReasons
  where
    aliasMap = M.fromList [(a, b) | TAlias a b <- tops]
    resolveName = chase (0 :: Int)
      where
        chase k n
          | k > 32 = n
          | Just nxt <- M.lookup n aliasMap = chase (k + 1) nxt
          | otherwise = n

    coTypeNames = S.fromList [resolveName n | TCoType n <- tops]
    typeDecls = M.fromList [(resolveName n, (ps, cs)) | TType n _ ps cs <- tops]
    shapeDecls = M.fromList [(resolveName n, fs) | TShape n fs <- tops]

    -- Check whether a type mentions `target` (directly or through ordinary
    -- type/record declarations).
    mentionsTarget :: Name -> S.Set Name -> Ty -> Bool
    mentionsTarget target seen = \case
      TCon c args ->
        let c' = resolveName c
         in c' == target
              || any (mentionsTarget target seen) args
              || ( S.notMember c' seen
                     && case M.lookup c' typeDecls of
                       Just (_, cs) ->
                         any (\(_, ts) -> any (mentionsTarget target (S.insert c' seen)) ts) cs
                       Nothing -> case M.lookup c' shapeDecls of
                         Just fs -> any (mentionsTarget target (S.insert c' seen) . snd) fs
                         Nothing -> False
                 )
      TTup ts -> any (mentionsTarget target seen) ts
      TArrT a b -> mentionsTarget target seen a || mentionsTarget target seen b
      TVApp _ args -> any (mentionsTarget target seen) args
      TRecT fs _ -> any (mentionsTarget target seen . snd) fs
      TVarT _ -> False
      TOther -> False

    -- Detect mutually recursive CoType declarations.
    coDeps :: Name -> [Name]
    coDeps name = case M.lookup name typeDecls of
      Nothing -> []
      Just (_, cs) ->
        [ other
          | other <- S.toList coTypeNames,
            other /= name,
            any (\(_, ts) -> any (mentionsTarget other S.empty) ts) cs
        ]

    coSccs = stronglyConnComp [(n, n, coDeps n) | n <- S.toList coTypeNames]
    mutualCoTypes = S.fromList (concat [ns | CyclicSCC ns <- coSccs])
    mutualErrs =
      [ issue n (n ++ ": mutually recursive CoType declarations (" ++ intercalate ", " ns ++ ") are not supported yet")
        | CyclicSCC ns <- coSccs,
          n <- ns
      ]

    -- Validate each non-mutual CoType declaration and collect its constructors'
    -- arities and recursive field paths.
    validateCoType :: Name -> ([Diagnostic.Diagnostic], Maybe (M.Map Name [RecPath]))
    validateCoType name
      | S.member name mutualCoTypes = ([], Nothing)
      | otherwise = case M.lookup name typeDecls of
          Nothing -> ([], Nothing)
          Just (params, cons) ->
            let fieldChecks =
                  [ (conName, validateField name conName params fty)
                    | (conName, fieldTys) <- cons,
                      fty <- fieldTys
                  ]
                errs = [issue name msg | (_, Left msg) <- fieldChecks]
             in if not (null errs)
                  then (errs, Nothing)
                  else
                    let conMap =
                          M.fromList
                            [ (resolveName conName, map (recPathOf name) fieldTys)
                              | (conName, fieldTys) <- cons
                            ]
                     in ([], Just conMap)

    recPathOf :: Name -> Ty -> RecPath
    recPathOf coName = \case
      TCon c [TCon inner _]
        | resolveName c == "Inf", resolveName inner == coName -> PathInf
      TArrT _ b -> case recPathOf coName b of
        PathNone -> PathNone
        p -> PathArrow p
      TTup ts ->
        let ps = map (recPathOf coName) ts
         in if all (== PathNone) ps then PathNone else PathTuple ps
      _ -> PathNone

    validateField :: Name -> Name -> [Name] -> Ty -> Either String Bool
    validateField coName conName params = go False
      where
        matchesParams args =
          length args == length params
            && and (zipWith (\a p -> case a of TVarT v -> v == p; _ -> False) args params)
        go underInf ty = case ty of
          TCon c args ->
            let c' = resolveName c
             in case (c', args) of
                  ("Inf", [inner])
                    | underInf ->
                        if mentionsTarget coName S.empty inner
                          then Left (coName ++ " (constructor " ++ conName ++ "): nested Inf around recursive occurrence is not supported")
                          else Right False
                    | otherwise -> go True inner
                  _
                    | c' == coName ->
                        if not underInf
                          then Left (coName ++ " (constructor " ++ conName ++ "): strict recursive field in CoType (wrap self-references in `Inf (...)`)")
                          else
                            if matchesParams args
                              then Right True
                              else Left (coName ++ " (constructor " ++ conName ++ "): irregular recursive occurrence in CoType (self-reference must use the declared type parameters)")
                    | mentionsTarget coName S.empty ty ->
                        Left (coName ++ " (constructor " ++ conName ++ "): unsupported type wrapper `" ++ c ++ "` around recursive occurrence of CoType " ++ coName)
                    | otherwise -> Right False
          TArrT a b
            | mentionsTarget coName S.empty a ->
                Left (coName ++ " (constructor " ++ conName ++ "): negative recursive occurrence of CoType " ++ coName ++ " in function argument")
            | otherwise -> go underInf b
          TTup ts -> or <$> mapM (go underInf) ts
          TVApp v args
            | any (mentionsTarget coName S.empty) args ->
                Left (coName ++ " (constructor " ++ conName ++ "): unsupported type wrapper `" ++ v ++ "` around recursive occurrence of CoType " ++ coName)
            | otherwise -> Right False
          TRecT fs _
            | any (mentionsTarget coName S.empty . snd) fs ->
                Left (coName ++ " (constructor " ++ conName ++ "): unsupported record wrapper around recursive occurrence of CoType " ++ coName)
            | otherwise -> Right False
          TVarT _ -> Right False
          TOther -> Right False

    validatedList = [(n, validateCoType n) | n <- S.toList coTypeNames]
    declErrs = mutualErrs ++ concat [es | (_, (es, _)) <- validatedList]
    validCoTypes = M.fromList [(n, cm) | (n, (_, Just cm)) <- validatedList]

    -- Explicit top-level signatures.
    sigMap = M.fromList [(n, (argTys, retTy)) | TSig n (argTys, retTy) _ <- tops]
    retTyHead (TCon c _) = Just (resolveName c)
    retTyHead _ = Nothing

    -- All recursive SCCs (both single self-recursive and mutual SCCs).
    recGroups :: [[Name]]
    recGroups =
      [ns | CyclicSCC ns <- sccs]
        ++ [[n] | AcyclicSCC n <- sccs, n `elem` callsOf n]

    -- Check an SCC if none of its members are in skipNames and every member
    -- has an explicit signature returning a valid CoType.
    memberSpec :: Name -> Maybe (Int, M.Map Name [RecPath])
    memberSpec fn = do
      (argTys, retTy) <- M.lookup fn sigMap
      coName <- retTyHead retTy
      conMap <- M.lookup coName validCoTypes
      pure (length argTys, conMap)

    checkGroup :: [Name] -> (S.Set Name, [(Name, String)])
    checkGroup ns
      | any (`S.member` skipNames) ns = (S.empty, [])
      | otherwise = case mapM (\n -> (,) n <$> memberSpec n) ns of
          Nothing -> (S.empty, [])
          Just specs ->
            let arityMap = M.fromList [(n, ar) | (n, (ar, _)) <- specs]
                conMaps = M.fromList [(n, cm) | (n, (_, cm)) <- specs]
             in case checkSccProducer resolveName ns arityMap conMaps clausesOf of
                  Right () -> (S.fromList ns, [])
                  Left why -> (S.empty, [(n, why) | n <- ns])

    groupResults = map checkGroup recGroups
    verified = S.unions (map fst groupResults)
    rejectReasons = M.fromList (concatMap snd groupResults)

-- Check all members of a recursive SCC together. Collect (caller, callee, isGuarded)
-- edges; reject immediately on any non-result-position or unsaturated reference;
-- accept iff removing all guarded edges leaves an acyclic call graph.
checkSccProducer ::
  (Name -> Name) ->
  [Name] ->
  M.Map Name Int ->
  M.Map Name (M.Map Name [RecPath]) ->
  (Name -> [([SPat], [SGuard], SExpr)]) ->
  Either String ()
checkSccProducer resolveName sccMembers arityMap conMaps clausesOf = do
  allEdges <- concat <$> mapM checkMember sccMembers
  let unguardedAdj =
        M.fromListWith (++) [(u, [v]) | (u, v, False) <- allEdges]
      unguardedSccs =
        stronglyConnComp [(n, n, nub (M.findWithDefault [] n unguardedAdj)) | n <- sccMembers]
      unguardedCycles =
        [ns | CyclicSCC ns <- unguardedSccs]
          ++ [[n] | AcyclicSCC n <- unguardedSccs, n `elem` M.findWithDefault [] n unguardedAdj]
  case unguardedCycles of
    [] -> Right ()
    (cyc : _) ->
      Left
        ( "unguarded recursive cycle involving "
            ++ intercalate ", " cyc
            ++ " (every recursive cycle must pass through a delayed CoType field)"
        )
  where
    sccSet = S.fromList sccMembers

    checkMember :: Name -> Either String [(Name, Name, Bool)]
    checkMember fn =
      let clauses = clausesOf fn
          arity = arityMap M.! fn
          conMap = conMaps M.! fn
       in if null clauses
            then Left (fn ++ ": no clauses found")
            else
              if any (\(ps, _, _) -> length ps /= arity) clauses
                then Left (fn ++ ": clause arity does not match declared signature arity (" ++ show arity ++ ")")
                else concat <$> mapM (checkClause fn conMap) (zip [1 :: Int ..] clauses)

    checkClause :: Name -> M.Map Name [RecPath] -> (Int, ([SPat], [SGuard], SExpr)) -> Either String [(Name, Name, Bool)]
    checkClause fn conMap (ci, (ps, gs, body)) = do
      bound <- checkGuards fn ci (S.fromList (concatMap patVars ps)) gs
      checkResult fn conMap ci False bound body

    checkGuards _ _ bound [] = Right bound
    checkGuards fn ci bound (GBool e : rest)
      | hasFreeRef sccSet bound e = Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in guard")
      | otherwise = checkGuards fn ci bound rest
    checkGuards fn ci bound (GPat p e : rest)
      | hasFreeRef sccSet bound e = Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in pattern guard")
      | otherwise = checkGuards fn ci (bound <> S.fromList (patVars p)) rest

    checkResult ::
      Name ->
      M.Map Name [RecPath] ->
      Int ->
      Bool ->
      S.Set Name ->
      SExpr ->
      Either String [(Name, Name, Bool)]
    checkResult fn conMap ci guarded bound expr = case unmark expr of
      SBlock stmts fin -> do
        bound' <- checkStmts fn ci bound stmts
        checkResult fn conMap ci guarded bound' fin
      SCase scrut arms ->
        if hasFreeRef sccSet bound scrut
          then Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in case scrutinee")
          else
            concat
              <$> mapM
                (\(p, b) -> checkResult fn conMap ci guarded (bound <> S.fromList (patVars p)) b)
                arms
      e ->
        let (hd, args) = peelApp e []
         in case unmark hd of
              SVar c
                | S.notMember c bound,
                  Just fieldPaths <- M.lookup (resolveName c) conMap,
                  length args == length fieldPaths ->
                    concat
                      <$> mapM
                        (checkPath fn conMap ci c bound)
                        (zip3 [0 :: Int ..] fieldPaths args)
              SVar g
                | S.member g sccSet, S.notMember g bound ->
                    let gArity = arityMap M.! g
                     in if length args /= gArity
                          then Left (fn ++ " (clause " ++ show ci ++ "): recursive reference to `" ++ g ++ "` is not a saturated call (" ++ show (length args) ++ " of " ++ show gArity ++ " arguments)")
                          else
                            if any (hasFreeRef sccSet bound) args
                              then Left (fn ++ " (clause " ++ show ci ++ "): recursive call to `" ++ g ++ "` contains a recursive reference in its arguments")
                              else Right [(fn, g, guarded)]
              SForce _
                | hasFreeRef sccSet bound e ->
                    Left (fn ++ " (clause " ++ show ci ++ "): immediate `force` of recursive call is not productive")
              _
                | hasFreeRef sccSet bound e ->
                    Left (fn ++ " (clause " ++ show ci ++ "): recursive reference is not in result position of a delayed CoType field")
                | otherwise -> Right []

    checkPath ::
      Name ->
      M.Map Name [RecPath] ->
      Int ->
      Name ->
      S.Set Name ->
      (Int, RecPath, SExpr) ->
      Either String [(Name, Name, Bool)]
    checkPath fn conMap ci conName bound (idx, path, expr) = goPath bound path expr
      where
        goPath bs PathNone e
          | hasFreeRef sccSet bs e =
              Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in non-recursive field " ++ show idx ++ " of `" ++ conName ++ "`")
          | otherwise = Right []
        goPath bs PathInf e = case unmark e of
          SBlock stmts fin -> do
            bs' <- checkStmts fn ci bs stmts
            goPath bs' PathInf fin
          SCase scrut arms ->
            if hasFreeRef sccSet bs scrut
              then Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in case scrutinee inside `" ++ conName ++ "`")
              else concat <$> mapM (\(p, b) -> goPath (bs <> S.fromList (patVars p)) PathInf b) arms
          SDelay delayed -> checkResult fn conMap ci True bs delayed
          _
            | hasFreeRef sccSet bs e ->
                Left (fn ++ " (clause " ++ show ci ++ "): recursive reference in field " ++ show idx ++ " of `" ++ conName ++ "` must be wrapped in `delay`")
            | otherwise -> Right []
        goPath bs (PathArrow inner) e = case unmark e of
          SBlock stmts fin -> do
            bs' <- checkStmts fn ci bs stmts
            goPath bs' (PathArrow inner) fin
          SCase scrut arms ->
            if hasFreeRef sccSet bs scrut
              then Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in case scrutinee inside `" ++ conName ++ "`")
              else concat <$> mapM (\(p, b) -> goPath (bs <> S.fromList (patVars p)) (PathArrow inner) b) arms
          SLam (p : ps) body ->
            let bs' = S.insert p bs
                body' = if null ps then body else SLam ps body
             in goPath bs' inner body'
          _
            | hasFreeRef sccSet bs e ->
                Left (fn ++ " (clause " ++ show ci ++ "): recursive reference in handler field " ++ show idx ++ " of `" ++ conName ++ "` must sit inside a handler lambda returning a delayed continuation")
            | otherwise -> Right []
        goPath bs (PathTuple elemPaths) e = case unmark e of
          SBlock stmts fin -> do
            bs' <- checkStmts fn ci bs stmts
            goPath bs' (PathTuple elemPaths) fin
          SCase scrut arms ->
            if hasFreeRef sccSet bs scrut
              then Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in case scrutinee inside `" ++ conName ++ "`")
              else concat <$> mapM (\(p, b) -> goPath (bs <> S.fromList (patVars p)) (PathTuple elemPaths) b) arms
          STup es | length es == length elemPaths ->
            concat <$> mapM (\(p, el) -> goPath bs p el) (zip elemPaths es)
          _
            | hasFreeRef sccSet bs e ->
                Left (fn ++ " (clause " ++ show ci ++ "): recursive reference in tuple field " ++ show idx ++ " of `" ++ conName ++ "` must sit in a returned tuple element")
            | otherwise -> Right []

    checkStmts _ _ bound [] = Right bound
    checkStmts fn ci bound (SBind x ps rhs : rest) =
      let rhsBound = bindingScope bound x ps rhs
       in if hasFreeRef sccSet rhsBound rhs
            then Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in strict binding `" ++ x ++ "`")
            else checkStmts fn ci (S.insert x bound) rest
    checkStmts fn ci bound (SBindPat p rhs : rest) =
      if hasFreeRef sccSet bound rhs
        then Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in strict pattern binding")
        else checkStmts fn ci (bound <> S.fromList (patVars p)) rest
    checkStmts fn ci bound (SUnit rhs : rest) =
      if hasFreeRef sccSet bound rhs
        then Left (fn ++ " (clause " ++ show ci ++ "): unguarded recursive reference in statement")
        else checkStmts fn ci bound rest

peelApp :: SExpr -> [SExpr] -> (SExpr, [SExpr])
peelApp (SMark _ e) acc = peelApp e acc
peelApp (SApp f a) acc = peelApp f (a : acc)
peelApp h acc = (h, acc)

hasFreeRef :: S.Set Name -> S.Set Name -> SExpr -> Bool
hasFreeRef targets = go
  where
    go bs = \case
      SMark _ x -> go bs x
      SVar v -> S.member v targets && S.notMember v bs
      SInt _ -> False
      SStrI segs -> any (\case SegExpr x -> go bs x; SegStr _ -> False) segs
      SApp a b -> go bs a || go bs b
      SLam ps b -> go (bs <> S.fromList ps) b
      SBlock ss fin -> goStmts bs ss fin
      SCase sc arms -> go bs sc || any (\(p, b) -> go (bs <> S.fromList (patVars p)) b) arms
      SBin _ a b -> go bs a || go bs b
      SUnary _ a -> go bs a
      SProj a _ -> go bs a
      SRec fs -> any (go bs . snd) fs
      SUpd m as -> go bs m || any (go bs . snd) as
      STup es -> any (go bs) es
      SList es -> any (go bs) es
      SGet _ -> False
      SWith _ p _ b -> go bs p || go bs b
      SPerform _ _ _ as -> any (go bs) as
      SHandle arms b ->
        any (\arm -> go (bs <> S.fromList (concatMap patVars (shPats arm))) (shBody arm)) arms
          || go bs b
      SExit x -> go bs x
      SStage l b -> go bs l || go bs b
      SDelay a -> go bs a
      SForce a -> go bs a

    goStmts bs [] fin = go bs fin
    goStmts bs (SBind x ps rhs : rest) fin =
      go (bindingScope bs x ps rhs) rhs || goStmts (S.insert x bs) rest fin
    goStmts bs (SBindPat p rhs : rest) fin =
      go bs rhs || goStmts (bs <> S.fromList (patVars p)) rest fin
    goStmts bs (SUnit rhs : rest) fin =
      go bs rhs || goStmts bs rest fin

issue :: Name -> String -> Diagnostic.Diagnostic
issue owner = Diagnostic.aboutDefinition owner . Diagnostic.diagnostic Diagnostic.SafetyError Nothing
