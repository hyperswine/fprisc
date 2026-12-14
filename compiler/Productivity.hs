{-# LANGUAGE LambdaCase #-}

-- Productivity.hs — CoType declaration validation and guarded corecursion
-- productivity checking, shared by both native FP-RISC and Sol.
--
-- P2 scope:
--   * Validate CoType declarations on resolved types across module boundaries:
--     allow regular self-references under `Inf` (with tuples and function
--     results along that path); reject strict recursive fields, negative
--     occurrences (function arguments), unknown type wrappers, irregular
--     self-references, and mutually recursive CoType declarations.
--   * Check direct guarded producers: self-recursive functions with explicit
--     signatures returning a known CoType, where every recursive reference is
--     a saturated call in result position of a syntactic `delay` placed in a
--     declared recursive field of a returned CoType constructor (including
--     nested returned constructors).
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
import Data.List (intercalate)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Diagnostic.Syntax as Diagnostic
import Frontend.Syntax
import Frontend.Traverse (patVars, unmark)

data ProductivityResult = ProductivityResult
  { prodVerified :: S.Set Name,
    prodDeclErrors :: [Diagnostic.Diagnostic],
    prodRejectReasons :: M.Map Name String
  }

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
    -- arities and direct recursive field indices.
    validateCoType :: Name -> ([Diagnostic.Diagnostic], Maybe (M.Map Name (Int, S.Set Int)))
    validateCoType name
      | S.member name mutualCoTypes = ([], Nothing)
      | otherwise = case M.lookup name typeDecls of
          Nothing -> ([], Nothing)
          Just (params, cons) ->
            let fieldChecks =
                  [ (conName, length fieldTys, idx, validateField name conName params fty)
                    | (conName, fieldTys) <- cons,
                      (idx, fty) <- zip [0 :: Int ..] fieldTys
                  ]
                errs = [issue name msg | (_, _, _, Left msg) <- fieldChecks]
             in if not (null errs)
                  then (errs, Nothing)
                  else
                    let conMap =
                          M.fromList
                            [ ( resolveName conName,
                                ( length fieldTys,
                                  S.fromList
                                    [ idx
                                      | (idx, fty) <- zip [0 :: Int ..] fieldTys,
                                        isDirectRecField name fty
                                    ]
                                )
                              )
                              | (conName, fieldTys) <- cons
                            ]
                     in ([], Just conMap)

    isDirectRecField :: Name -> Ty -> Bool
    isDirectRecField coName = \case
      TCon c [TCon inner _] -> resolveName c == "Inf" && resolveName inner == coName
      _ -> False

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

    -- Direct self-recursive producer candidates.
    directRecs =
      [fn | CyclicSCC [fn] <- sccs]
        ++ [fn | AcyclicSCC fn <- sccs, fn `elem` callsOf fn]

    candidates =
      [ (fn, length argTys, conMap)
        | fn <- directRecs,
          S.notMember fn skipNames,
          Just (argTys, retTy) <- [M.lookup fn sigMap],
          Just coName <- [retTyHead retTy],
          Just conMap <- [M.lookup coName validCoTypes]
      ]

    outcomes =
      [ (fn, checkDirectProducer resolveName fn arity conMap (clausesOf fn))
        | (fn, arity, conMap) <- candidates
      ]

    verified = S.fromList [fn | (fn, Right ()) <- outcomes]
    rejectReasons = M.fromList [(fn, why) | (fn, Left why) <- outcomes]

checkDirectProducer ::
  (Name -> Name) ->
  Name ->
  Int ->
  M.Map Name (Int, S.Set Int) ->
  [([SPat], [SGuard], SExpr)] ->
  Either String ()
checkDirectProducer resolveName fn arity conMap clauses
  | null clauses = Left "no clauses found"
  | any (\(ps, _, _) -> length ps /= arity) clauses =
      Left ("clause arity does not match declared signature arity (" ++ show arity ++ ")")
  | otherwise = mapM_ checkClause (zip [1 :: Int ..] clauses)
  where
    checkClause (ci, (ps, gs, body)) = do
      bound <- checkGuards ci (S.fromList (concatMap patVars ps)) gs
      checkResult ci False bound body

    checkGuards _ bound [] = Right bound
    checkGuards ci bound (GBool e : rest)
      | hasFreeRef fn bound e = Left ("clause " ++ show ci ++ ": unguarded recursive reference in guard")
      | otherwise = checkGuards ci bound rest
    checkGuards ci bound (GPat p e : rest)
      | hasFreeRef fn bound e = Left ("clause " ++ show ci ++ ": unguarded recursive reference in pattern guard")
      | otherwise = checkGuards ci (bound <> S.fromList (patVars p)) rest

    checkResult :: Int -> Bool -> S.Set Name -> SExpr -> Either String ()
    checkResult ci guarded bound expr = case unmark expr of
      SBlock stmts fin -> do
        bound' <- checkStmts ci bound stmts
        checkResult ci guarded bound' fin
      SCase scrut arms -> do
        if hasFreeRef fn bound scrut
          then Left ("clause " ++ show ci ++ ": unguarded recursive reference in case scrutinee")
          else
            mapM_
              (\(p, b) -> checkResult ci guarded (bound <> S.fromList (patVars p)) b)
              arms
      e ->
        let (hd, args) = peelApp e []
         in case unmark hd of
              SVar c
                | S.notMember c bound,
                  Just (conArity, recFields) <- M.lookup (resolveName c) conMap,
                  length args == conArity ->
                    mapM_ (checkConArg ci c recFields bound) (zip [0 :: Int ..] args)
              SVar f
                | f == fn, S.notMember f bound ->
                    if not guarded
                      then Left ("clause " ++ show ci ++ ": unguarded recursive call to `" ++ fn ++ "` (must sit inside a delayed recursive CoType field)")
                      else
                        if length args /= arity
                          then Left ("clause " ++ show ci ++ ": recursive reference to `" ++ fn ++ "` is not a saturated call (" ++ show (length args) ++ " of " ++ show arity ++ " arguments)")
                          else
                            if any (hasFreeRef fn bound) args
                              then Left ("clause " ++ show ci ++ ": recursive call to `" ++ fn ++ "` contains a recursive reference in its arguments")
                              else Right ()
              SForce _
                | hasFreeRef fn bound e ->
                    Left ("clause " ++ show ci ++ ": immediate `force` of recursive call to `" ++ fn ++ "` is not productive")
              _
                | hasFreeRef fn bound e ->
                    Left ("clause " ++ show ci ++ ": recursive reference to `" ++ fn ++ "` is not in result position of a delayed CoType field")
                | otherwise -> Right ()

    checkConArg ci conName recFields bound (idx, arg)
      | S.member idx recFields = case unmark arg of
          SDelay delayed -> checkResult ci True bound delayed
          _ ->
            if hasFreeRef fn bound arg
              then Left ("clause " ++ show ci ++ ": recursive reference in field " ++ show idx ++ " of `" ++ conName ++ "` must be wrapped in `delay`")
              else Right ()
      | hasFreeRef fn bound arg =
          Left ("clause " ++ show ci ++ ": unguarded recursive reference in non-recursive field " ++ show idx ++ " of `" ++ conName ++ "`")
      | otherwise = Right ()

    checkStmts _ bound [] = Right bound
    checkStmts ci bound (SBind x ps rhs : rest) =
      let rhsBound = bound <> S.fromList (x : ps)
       in if hasFreeRef fn rhsBound rhs
            then Left ("clause " ++ show ci ++ ": unguarded recursive reference in strict binding `" ++ x ++ "`")
            else checkStmts ci (S.insert x bound) rest
    checkStmts ci bound (SBindPat p rhs : rest) =
      if hasFreeRef fn bound rhs
        then Left ("clause " ++ show ci ++ ": unguarded recursive reference in strict pattern binding")
        else checkStmts ci (bound <> S.fromList (patVars p)) rest
    checkStmts ci bound (SUnit rhs : rest) =
      if hasFreeRef fn bound rhs
        then Left ("clause " ++ show ci ++ ": unguarded recursive reference in statement")
        else checkStmts ci bound rest

peelApp :: SExpr -> [SExpr] -> (SExpr, [SExpr])
peelApp (SMark _ e) acc = peelApp e acc
peelApp (SApp f a) acc = peelApp f (a : acc)
peelApp h acc = (h, acc)

hasFreeRef :: Name -> S.Set Name -> SExpr -> Bool
hasFreeRef target = go
  where
    go bs = \case
      SMark _ x -> go bs x
      SVar v -> v == target && S.notMember v bs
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
      go (bs <> S.fromList (x : ps)) rhs || goStmts (S.insert x bs) rest fin
    goStmts bs (SBindPat p rhs : rest) fin =
      go bs rhs || goStmts (bs <> S.fromList (patVars p)) rest fin
    goStmts bs (SUnit rhs : rest) fin =
      go bs rhs || goStmts bs rest fin

issue :: Name -> String -> Diagnostic.Diagnostic
issue owner = Diagnostic.aboutDefinition owner . Diagnostic.diagnostic Diagnostic.SafetyError Nothing
