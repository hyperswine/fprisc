{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Linearity checking over surface syntax and ownership-shape evidence.
module Frontend.Linearity
  (LinInfo(..), LinearityResult, checkLinearity, linearityDiagnostics, linearityConstraints,
   shapeOfTyIn, buildLinInfo, builtinConSh, builtinConAr,
   conFields, Cnt, LRes, lcheck, wildLinErrs, bindPat, linExpr) where

import Core.Syntax ( Name )
import qualified Diagnostic.Syntax as Diagnostic
import Ownership.Shape (Finding(..),atFinding)
import Source.Span (SourceOffset(..))
import Data.List ( foldl', intercalate, isPrefixOf, nub, sort, stripPrefix )
import Data.Maybe ( fromMaybe, isJust, isNothing )
import Frontend.LinearTypes ( answerTypes, declaredLinear )
import Frontend.Paths ( shapeTyTable )
import Frontend.Syntax
    ( Ty(..),
      STop(TBind, TAlias, TSig, TType),
      SGuard(GPat, GBool),
      SPat(..),
      SStmt(SBindPat, SBind, SUnit),
      Seg(SegExpr),
      SExpr(..) )
import Frontend.Traverse ( sFree, transformE, unmark )
import Ownership.Shape
    ( LShape(..),
      isLin,
      hardLin,
      eraseVars,
      lvars,
      handleTypes,
      lcon,
      lown,
      Uses (..),
      At,
      noUses,
      hasAnswer,
      demandCopyable,
      demandNoAnswer,
      copiedVar,
      owesVar,
      owesOf,
      substL,
      bindingsL,
      matchL,
      demandOwnership,
      joinLShape,
      projectOwnership,
      updateOwnership,
      fnParamShape,
      fnResultShape,
      fnResultArity,
      fnVarInfo,
      fnPathName,
      fnVarNested,
      heldVar,
      fieldVar,
      heldAt,
      heldOf,
      heldOfVar,
      heldVarsAt,
      callableArity,
      repeatedCallbackPrims,
      closureShape )
import qualified Data.Map.Strict as M
    ( delete,
      empty,
      filter,
      keys,
      lookup,
      null,
      toList,
      union,
      findWithDefault,
      fromList,
      fromListWith,
      insert,
      intersectionWith,
      map,
      singleton,
      unionWith,
      Map )
import qualified Data.Set as S ( Set, notMember, empty, insert )


--------------------------------------------------------------------------------
-- Linearity checker (static, pre-desugar).
--------------------------------------------------------------------------------

-- liUnres: per function, the type variables of its signature that its body
-- duplicates or discards, so a call may not instantiate them with an owner.
-- Derived from the bodies by lcheck itself (a fixpoint, callees first).
data LinInfo = LinInfo
  { liLinTys :: [Name],
    liSigs :: M.Map Name ([LShape], LShape),
    liConSh :: M.Map Name (LShape, [LShape]),
    liConAr :: M.Map Name Int,
    liUnres :: M.Map Name [Name],
    -- per constructor, per field: the field's shape with every function
    -- type in it as `fieldVar`, for the construction check (none when the
    -- constructor has no function-typed field)
    liConFnFields :: M.Map Name [LShape],
    -- the types that owe an answer, what inference recorded about them, and the
    -- definition and source mark being checked, which key that record
    liAnswers :: [Name],
    liUses :: Uses,
    liAt :: At
  }

-- a declared type's constructor applied to these arguments' shapes
named :: [Name] -> [Name] -> Name -> [LShape] -> LShape
named answers lin n as
  | n == "Reply" = if null as then LU else LAns n [] -- its parameter is what the answer is, not a value held
  | n `elem` answers = LAns n as
  | n `elem` lin = lown n as
  | otherwise = lcon n as

-- A NAMED record type (`Cols = Record { xs : Vector Int, ... }`, a TShape) is the
-- record it names: its owned fields are owned through a declared signature
-- exactly as they are through an inferred one or a record type spelled out
-- in the signature.  Without this a declared `Cols -> Cols` was a hole: the
-- name resolved to an unrestricted constructor and the vectors inside were
-- invisible to the checker (docs/2026-10-19-STD-SUITE-REPAIRS.md).
shapeOfTyIn :: [Name] -> [Name] -> M.Map Name [(Name, Ty)] -> Ty -> LShape
shapeOfTyIn answers lin shapes = go S.empty
  where
    go seen = \case
      TTup ts -> LTupS (map (go seen) ts)
      TCon n [] | Just fs <- M.lookup n shapes, n `S.notMember` seen -> LRecS [(f, go (S.insert n seen) t) | (f, t) <- fs] False
      TCon n as -> named answers lin n (map (go seen) as)
      TVarT v -> LVar v
      TArrT _ _ -> LU
      TVApp _ _ -> LU
      TRecT fs row -> LRecS [(f, go seen t) | (f, t) <- fs] (isJust row)
      TOther -> LU

buildLinInfo :: [STop] -> LinInfo
buildLinInfo tops = LinInfo lin sigs conSh conAr M.empty conFn answers noUses (Nothing, Nothing)
  where
    -- TAlias resolves here too (the sol profile's module aliasing):
    -- an alias of a linear type is linear, and its constructors carry
    -- the target's shapes/arities
    aliases = [(t, tgt) | TAlias t tgt <- tops]
    lin0 = declaredLinear tops
    answers = answerTypes tops
    lin = lin0 ++ [t | (t, tgt) <- aliases, tgt `elem` lin0]
    -- function-typed parameters are symbolic callables and a
    -- function-typed result records its arity (docs/2026-11-09-CALLABLE-OWNERSHIP.md)
    sigs = M.fromList [(n, (zipWith param [0 ..] ps, result r)) | TSig n (ps, r) _ <- tops]
    param :: Int -> Ty -> LShape
    param i t = case t of
      TArrT _ _ -> fnParamShape i (arrows t)
      _ -> callables (\path k -> LVar (fnPathName (i : path) k)) t
    field t = case t of
      TArrT _ _ -> fnResultShape (arrows t)
      _ -> callables (\_ k -> fnResultShape k) t
    result t = case arrows t of
      0 -> callables (\_ _ -> LVar heldVar) t
      k -> fnResultShape k
    arrows (TArrT _ b) = 1 + arrows b
    arrows _ = 0 :: Int
    -- the shape of a type with each function type nested in it replaced
    -- by `at path arity`; a type with no function in it is exactly `sh`
    callables at t0 = if hasArrow t0 then walk [] t0 else sh t0
      where
        walk path t = case t of
          TArrT _ _ -> at path (arrows t)
          _ | not (hasArrow t) -> sh t
          TTup ts -> LTupS (zipWith (\j u -> walk (path ++ [j]) u) [0 ..] ts)
          TRecT fs row -> LRecS [(f, walk (path ++ [j]) u) | (j, (f, u)) <- zip [0 ..] fs] (isJust row)
          TCon n as | not (null as) -> named answers lin n (zipWith (\j u -> walk (path ++ [j]) u) [0 ..] as)
          _ -> sh t
    hasArrow t = case t of
      TArrT _ _ -> True
      TTup ts -> any hasArrow ts
      TRecT fs _ -> any (hasArrow . snd) fs
      TCon _ as -> any hasArrow as
      _ -> False
    conFn = M.fromList [(c, map (callables (\_ _ -> LVar fieldVar)) tys) | TType _ _ _ cs <- tops, (c, tys) <- cs, any hasArrow tys]
    -- a constructor of a generic type makes `T a b` with its parameters
    -- symbolic; the fields are the declared field types, parameters symbolic
    conSh0 = M.union
      (M.fromList [(c, (named answers lin t (map LVar params), map field tys)) | TType t _ params cs <- tops, (c, tys) <- cs])
      builtinConSh
    conSh = foldl' (\m (t, tgt) -> maybe m (\e -> M.insert t e m) (M.lookup tgt m)) conSh0 aliases
    conAr0 = M.union (M.fromList [(c, length tys) | TType _ _ _ cs2 <- tops, (c, tys) <- cs2]) builtinConAr
    conAr = foldl' (\m (t, tgt) -> maybe m (\e -> M.insert t e m) (M.lookup tgt m)) conAr0 aliases
    sh = shapeOfTyIn answers lin (shapeTyTable tops)

-- the prelude's own generic containers: Result and List
builtinConSh :: M.Map Name (LShape, [LShape])
builtinConSh =
  M.fromList
    [ ("Ok", (LCon "Result" False [LVar "a", LVar "e"], [LVar "a"])),
      ("Err", (LCon "Result" False [LVar "a", LVar "e"], [LVar "e"])),
      ("None", (LCon "Option" False [LVar "a"], [])),
      ("Some", (LCon "Option" False [LVar "a"], [LVar "a"])),
      ("Cons", (LCon "List" False [LVar "a"], [LVar "a", LCon "List" False [LVar "a"]])),
      ("Nil", (LCon "List" False [LVar "a"], []))
    ]

builtinConAr :: M.Map Name Int
builtinConAr = M.fromList [("Ok", 1), ("Err", 1), ("None", 0), ("Some", 1), ("Cons", 2), ("Nil", 0)]

-- the fields a constructor pattern binds, instantiated from the scrutinee's
-- shape.  A scrutinee whose structure is unknown but owned (a plain LL,
-- reached by a join) is taken to own every generic field.
conFields :: LinInfo -> Name -> LShape -> Maybe [LShape]
conFields li c s = do
  (retSh, args) <- M.lookup c (liConSh li)
  let b = bindingsL [retSh] [s]
      dflt = if hardLin s && M.null b then LL else LU
  pure (map (substL b dflt) args)

type Cnt = M.Map Name Int

type LRes = ([Finding], Maybe Cnt, LShape)

-- The unrestricted-variable constraints come from the bodies and from the
-- calls those bodies make, so they are computed to a fixpoint: a round
-- derives each function's constraints from the current table, and the
-- errors of the round in which the table stops changing are the answer.
data LinearityResult = LinearityResult [Diagnostic.Diagnostic] (M.Map Name [Name])
linearityDiagnostics :: LinearityResult -> [Diagnostic.Diagnostic]
linearityDiagnostics (LinearityResult ds _)=ds
linearityConstraints :: LinearityResult -> M.Map Name [Name]
linearityConstraints (LinearityResult _ constraints)=constraints
checkLinearity :: LinInfo -> [STop] -> LinearityResult
checkLinearity li tops = LinearityResult (clashes ++ linearityDiagnostics result) (linearityConstraints result)
  where
    result = go (M.map (sort . nub) (M.unionWith (++) (liUnres li) primCallbacks))
    -- the handle types' parameter is not a value held (Ownership.Shape.handleTypes)
    clashes = [Diagnostic.diagnostic Diagnostic.LinearityError Nothing ("type " ++ t ++ " has the name of the built-in actor handle type: choose another name")
              | TType t _ (_ : _) _ <- tops, t `elem` handleTypes]
    -- a source definition of the same name (a module's own `map`) is read
    -- from its body instead
    defined = [n | TBind n _ _ _ <- tops]
    primCallbacks = M.fromList [(n, vs) | n <- repeatedCallbackPrims, n `notElem` defined, Just (ps, _) <- [M.lookup n (liSigs li)],
                                         let vs = [v | LVar v <- ps, isJust (fnVarInfo v)], not (null vs)]
    -- Each round unions obligations into the old table. The functions and
    -- shape variables are finite, so strict growth terminates. A fixed round
    -- cap could return incomplete ownership evidence for a long wrapper chain.
    go unres =
      let result=checkLinearityRound li {liUnres=unres} tops
          next=linearityConstraints result
      in if next==unres then result else go next

-- Compatibility projections. Compiler consumers keep diagnostics/constraints
-- coupled in the named result and never inspect encoded string markers.
lcheck :: LinInfo -> [STop] -> [String]
lcheck li=map Diagnostic.renderLegacyDiagnostic . linearityDiagnostics . checkLinearity li
checkLinearityRound :: LinInfo -> [STop] -> LinearityResult
checkLinearityRound li tops = LinearityResult (concat [es | (_, es, _) <- results])
  (M.unionWith merge (liUnres li) (M.fromList [(n, cs) | (n, _, cs) <- results, not (null cs)]))
  where
    merge a b = sort (nub (a ++ b))
    results = [(n, [Diagnostic.inDefinition n (Diagnostic.diagnostic Diagnostic.LinearityError offset message)
                   | Violation offset message<-raw],sort (nub [v | RequireUnrestricted v<-raw]))
              | (n,clauses)<-groups,let raw=concatMap (checkClause n) clauses]
    groups = groupTB [b | b@TBind {} <- tops]
    groupTB [] = []
    groupTB (TBind n ps g b : rest) = let (same, others) = span (\(TBind n' _ _ _) -> n' == n) rest in (n, (ps, g, b) : [(p', g', b') | TBind _ p' g' b' <- same]) : groupTB others
    groupTB (_ : rest) = groupTB rest

    checkClause n (pats0, g, body0) =
      -- A clause may bind fewer parameters than its signature declares
      -- (`at t = fn n -> ...` for `Token -> Int -> Int`): the parameters
      -- it does bind still carry their shapes.  A guardless clause whose
      -- body is a lambda binds the lambda's parameters as its own
      -- (`twice = fn f -> (f 0, f 1)` is `twice f = (f 0, f 1)`), so a
      -- callable parameter of a lambda-bodied definition is checked too.
      let (pats, body) = if null g then absorb pats0 body0 else (pats0, body0)
          absorb ps b = case b of
            SMark _ inner | SLam {} <- unmark inner -> absorb ps inner
            SLam xs inner -> absorb (ps ++ map PVar xs) inner
            _ -> (ps, b)
          unmark (SMark _ e) = unmark e
          unmark e = e
          -- the declared result this clause's body produces: the
          -- signature's, or a function (of the parameters it leaves)
          declResult = case M.lookup n (liSigs li) of
            Just (ps, r)
              | length ps == length pats -> r
              | length ps > length pats -> fnResultShape (length ps - length pats)
            _ -> LU
          paramShapes = case M.lookup n (liSigs li) of
            Just (ps, _) | length ps >= length pats -> take (length pats) ps
            Just (ps, r) | fnResultArity r > 0 -> ps ++ replicate (length pats - length ps) LU
            _ -> replicate (length pats) LU
          binds = concat (zipWith (bindPat li) pats paramShapes)
          wildErrs = concat (zipWith (wildLinErrs li) pats paramShapes)
          env = M.fromList binds
          (genv, ge, gc) =
            foldl'
              ( \(en, errs, cnt) (index, gd) -> case gd of
                  GBool gx ->
                    let (e', c', _) = lin' en gx
                     in (en, errs ++ e', M.unionWith (+) cnt (fromMaybe M.empty c'))
                  GPat p gx ->
                    let (e', c', sh) = lin' en gx
                        new = bindPat li p sh
                        en' = M.union (M.fromList new) en
                        -- A failed guard can fall through without disposing
                        -- of a newly created owner. Until failure cleanup is
                        -- modeled, only irrefutable owner bindings are legal.
                        failureErr = concat [demandOwnership sh "a refutable pattern guard may discard a linear result; use an explicit case" | not (irrefutable p)]
                          ++ concat [demandOwnership sh "a later failing guard may discard a newly bound linear value; use an explicit case" | any canFail (drop (index + 1) g)]
                        shadowErr = concat [demandOwnership old ("pattern guard shadows an existing linear variable '" ++ v ++ "'") | (v, _) <- new, Just old <- [M.lookup v en]]
                     in (en', errs ++ e' ++ wildLinErrs li p sh ++ failureErr ++ shadowErr, M.unionWith (+) cnt (fromMaybe M.empty c'))
              )
              (env, [], M.empty)
              (zip [0 ..] g)
          (be, bc, bodyShape) = lin' genv body
          -- a body that returns a single-use closure where the signature
          -- has a function type (an owner it created or holds itself,
          -- not one a caller handed it) makes every result single-use
          heldErr = [RequireUnrestricted heldVar | heldAt declResult bodyShape]
            ++ [RequireUnrestricted (heldOf v) | v <- heldVarsAt declResult bodyShape]
          linear = [v | (v, s) <- M.toList genv, isLin s]
          guardUsed = M.keys (M.filter (> 0) gc)
          guardErr = concat [demandOwnership (M.findWithDefault LU v genv) ("guard uses linear variable(s) " ++ show guardUsed ++ " (guards may re-evaluate on fallthrough)") | v <- guardUsed]
          useErrs = case bc of
            Nothing -> []
            Just c -> concat [demandOwnership (M.findWithDefault LU v genv) ("linear variable '" ++ v ++ "' used " ++ show (M.findWithDefault 0 v c) ++ " time(s), expected exactly 1") | v <- linear, M.findWithDefault 0 v c /= 1]
       in nub (wildErrs ++ ge ++ be ++ guardErr ++ useErrs ++ heldErr)
      where
        lin' = linExpr li {liAt = (Just n, Nothing)}
        irrefutable (PVar _) = True
        irrefutable (PSig _ _) = True
        irrefutable (PTup ps) = all irrefutable ps
        irrefutable (PRec _) = True
        irrefutable _ = False
        canFail (GBool _) = True
        canFail (GPat p _) = not (irrefutable p)

-- a WILDCARD that swallows a linear shape is a silent leak: the value
-- is never counted, never consumed, never dropped.  Refuse it -- bind
-- a name and consume it (or `drop` it) instead.  Distributes through
-- tuple patterns so `(x, _) = Vector.get i v` (discarding the returned
-- HANDLE) is caught too.
wildLinErrs :: LinInfo -> SPat -> LShape -> [Finding]
wildLinErrs li p s = case p of
  PWild -> demandOwnership s "a linear value is DISCARDED by `_` -- bind it and consume it (or drop it explicitly)"
  PTup ps -> case s of
    LTupS ss | length ss == length ps -> concat (zipWith (wildLinErrs li) ps ss)
    _ -> []
  PRec names -> case s of
    LRecS fs open ->
      concat [demandOwnership sh ("record pattern discards linear field '" ++ f ++ "'; bind every owned field") | (f, sh) <- fs, f `notElem` names]
        ++ concat [demandOwnership s "cannot destructure an owned record with an open row; its remaining owners are unknown" | open]
    _ -> []
  -- A successful resource-opening constructor can hide a linear field.
  -- Checking only the outer pattern misses `Opened _` and nested forms.
  -- The fields are instantiated from the scrutinee: `Box _` on a Box Token
  -- discards the token.
  PCon c ps -> case conFields li c s of
    Just ss | length ss == length ps -> concat (zipWith (wildLinErrs li) ps ss)
    _ -> []
  _ -> []

bindPat :: LinInfo -> SPat -> LShape -> [(Name, LShape)]
bindPat li p s = case p of
  PVar x -> [(x, s)]
  PSig x _ -> [(x, s)] -- erased by erasePSig; PVar behavior if one survives
  PWild -> []
  PInt _ -> []
  PStr _ -> []
  PRec fs -> case s of
    LRecS fields _ -> [(f, fromMaybe LU (lookup f fields)) | f <- fs]
    _ -> [(f, LU) | f <- fs]
  PTup ps -> case s of
    LTupS ss | length ss == length ps -> concat (zipWith (bindPat li) ps ss)
    _ -> concatMap (\q -> bindPat li q LU) ps
  PCon c ps -> case conFields li c s of
    Just argShapes | length argShapes == length ps -> concat (zipWith (bindPat li) ps argShapes)
    _ -> concatMap (\q -> bindPat li q LU) ps

-- the message for rendering an owner (interpolation, str, print)
renderLinear :: String
renderLinear = "rendering counts as the linear value's one use and releases nothing; give its type a show that hands it back, (String, T)"

linExpr :: LinInfo -> M.Map Name LShape -> SExpr -> LRes
linExpr = linSExpr

-- Helpers

plusCnt :: Maybe Cnt -> Maybe Cnt -> Maybe Cnt
plusCnt (Just a) (Just b) = Just (M.unionWith (+) a b)
plusCnt _ _ = Nothing

linSExpr :: LinInfo -> M.Map Name LShape -> SExpr -> LRes
linSExpr li env = \case
  SMark offset e -> let (findings, count, shape) = linSExpr li {liAt = (fst (liAt li), Just (SourceOffset offset))} env e
                    in (map (atFinding (SourceOffset offset)) findings, count, shape)
  SVar v -> case M.lookup v env of
    Just s | isLin s -> ([], Just (M.singleton v 1), s)
    Just s -> ([], Just M.empty, s)
    Nothing -> (useFindings li v, Just M.empty, globalShape li v)
  SInt _ -> ([], Just M.empty, LU)
  SStrI segs ->
    let rs = [linSExpr li env e | SegExpr e <- segs]
        rendered = concat [demandOwnership sh renderLinear | (_, _, sh) <- rs]
     in (concat [e | (e, _, _) <- rs] ++ rendered, foldl' plusCnt (Just M.empty) [c | (_, c, _) <- rs], LU)
  e@SApp {} -> appSpine li env e
  SBin "|>" a f -> linSExpr li env (SApp f a)
  SBin "::" a b -> linSExpr li env (SApp (SApp (SVar "Cons") a) b)
  SBin ">>" a b ->
    let (e1, c1, s1) = linSExpr li env a; (e2, c2, s2) = linSExpr li env b
        e1d = demandOwnership s1 "(>>) discards a linear value -- bind it and consume it (or drop it explicitly)"
     in (e1 ++ e1d ++ e2, plusCnt c1 c2, s2)
  SBin _ a b ->
    let (e1, c1, _) = linSExpr li env a; (e2, c2, _) = linSExpr li env b
     in (e1 ++ e2, plusCnt c1 c2, LU)
  SUnary _ a ->
    let (e1, c1, _) = linSExpr li env a
     in (e1, c1, LU)
  SProj e field ->
    let (er, c, sh) = linSExpr li env e
        (errs, result) = projectOwnership field sh
     in (er ++ errs, c, result)
  SRec fs ->
    let rs = map (linSExpr li env . snd) fs
        fields = zip (map fst fs) [s | (_, _, s) <- rs]
        repeated = M.filter (> (1 :: Int)) (M.fromListWith (+) [(f, 1) | (f, _) <- fields])
        errs = concat [demandOwnership s ("duplicate record field '" ++ f ++ "' discards or aliases an owned value") | f <- M.keys repeated, (n, s) <- fields, n == f]
     in (concat [e | (e, _, _) <- rs] ++ errs, foldl' plusCnt (Just M.empty) [c | (_, c, _) <- rs], LRecS fields False)
  SUpd m as
    | SVar v <- unmark m, Just vsh <- M.lookup v env, isLin vsh -> updateOwned li env m v vsh as
  SUpd m as ->
    let base@(_, _, sh) = linSExpr li env m
        updates = map (linSExpr li env . snd) as
        rs = base : updates
        fields = zip (map fst as) [s | (_, _, s) <- updates]
        (errs, result) = foldl' (\(es, old) (path, new) -> let (more, next) = updateOwnership path new old in (es ++ more, next)) ([], sh) fields
     in (concat [e | (e, _, _) <- rs] ++ errs, foldl' plusCnt (Just M.empty) [c | (_, c, _) <- rs], result)
  SList es ->
    let rs = map (linSExpr li env) es
        sh = lcon "List" [foldl' joinLShape LU [s | (_, _, s) <- rs]]
     in (concat [e | (e, _, _) <- rs], foldl' plusCnt (Just M.empty) [c | (_, c, _) <- rs], sh)
  STup es ->
    let rs = map (linSExpr li env) es
     in (concat [e | (e, _, _) <- rs], foldl' plusCnt (Just M.empty) [c | (_, c, _) <- rs], LTupS [s | (_, _, s) <- rs])
  SLam ps body ->
    -- a lambda may CAPTURE linear values: defining it consumes them
    -- (they live in the closure now), the body must use each
    -- exactly once, and the closure itself becomes LINEAR -- one
    -- application, enforced by the same counting as any LL value.
    -- (Runtime: the PAP carries the handle; the saturating apply
    -- hands it on.  A never-applied linear closure strands its
    -- handle -- consumed, not unsafe.)
    let shapes = paramShapesAt li ps
        (pe, bc) = linFunction li env (zip ps shapes ++ [(p, LU) | p <- drop (length shapes) ps]) body
        caps = [(v, s) | v <- sFree body, v `notElem` ps, Just s <- [M.lookup v env], isLin s]
        capErrs = case bc of
          Nothing -> []
          Just cc ->
            concat [ demandOwnership s ("lambda body uses linear capture '" ++ v ++ "' " ++ show k ++ " time(s), expected exactly 1")
              | (v, s) <- caps, let k = M.findWithDefault 0 v cc, k /= 1 ]
        -- the closure owns what it captured: applying it twice is
        -- refused outright for a sure owner, and constrains the type
        -- variable for a possible one
        sh = closureShape (map snd caps)
     in (pe ++ capErrs, bc, sh)
  SCase scrut arms ->
    let (se, sc, sshape) = linSExpr li env scrut
        armRes = map (checkArm li env sshape) arms
        errs = se ++ concat [e | (e, _, _) <- armRes]
        live = [(c, s) | (_, Just c, s) <- armRes]
        agree = case live of
          [] -> []
          ((c0, _) : rest) -> concat [demandOwnership (M.findWithDefault LU v env) ("case branches disagree on use of linear variable(s) " ++ show (disagreeing c0 c)) | (c, _) <- rest, v <- disagreeing c0 c]
        total = case live of
          [] -> Nothing
          ((c0, _) : _) -> plusCnt sc (Just c0)
        shape = foldl' joinLShape LU (map snd live)
     in (errs ++ agree, total, shape)
  SBlock stmts final -> linBlock li env stmts final
  SDelay body ->
    -- `delay e` is call-by-name and unrestricted (it may be forced 0 or many
    -- times), so it may not capture any linear or possibly-linear value
    -- (direct, aliased, in a tuple/record/constructor, or a single-use
    -- closure/handler).
    let caps = [(v, s) | v <- sFree body, Just s <- [M.lookup v env], isLin s]
        capErrs = concat [demandOwnership s ("delay cannot capture linear value '" ++ v ++ "'" ++ closureNote s) | (v, s) <- caps]
        env' = foldr (\(v, _) -> M.insert v LU) env caps
        (be, _, bodyShape) = linSExpr li env' body
     in (capErrs ++ be, Just M.empty, lcon "Inf" [bodyShape])
  SForce e ->
    let (es, c, sh) = linSExpr li env e
        res = case sh of
          LCon "Inf" False [inner] -> inner
          _ -> LU
     in (es, c, res)

-- The recorded shapes of these parameters, with the definition's own type
-- variables in the names its signature gives them.
paramShapesAt :: LinInfo -> [Name] -> [LShape]
paramShapesAt li ps = map (inSignature li)
  (fromMaybe [] (M.lookup (liAt li, ps) (paramsOf (liUses li))))

inSignature :: LinInfo -> LShape -> LShape
inSignature li = substL (M.fromList [(v, LVar (owesOf w)) | (v, w) <- ownVars li]) LU

-- (variable in the recorded shapes, variable in the signature)
ownVars :: LinInfo -> [(Name, Name)]
ownVars li = fromMaybe [] $ do
  owner <- fst (liAt li)
  body <- M.lookup owner (bodiesOf (liUses li))
  (declared, _) <- M.lookup owner (liSigs li)
  pure [(v, w) | (v, LVar w) <- M.toList (bindingsL body declared)]

-- a native build spells a local function `$localVector.NAME.SITE`
localName :: Name -> String
localName g = maybe g (reverse . drop 1 . dropWhile (/= '.') . reverse) (stripPrefix "$localVector." g)

genericLocal :: LShape
genericLocal = LCon "generic" False [LU]

-- The body of a lambda or local function under its parameters' shapes. Only a
-- parameter that owes an answer is counted: the others' shapes are not recorded.
linFunction :: LinInfo -> M.Map Name LShape -> [(Name, LShape)] -> SExpr -> ([Finding], Maybe Cnt)
linFunction li env params body =
  let (be, bc, _) = linSExpr li (M.union (M.fromList params) env) body
      owed = [(p, s) | (p, s) <- params, isLin s]
      shown p = if take 1 p == "_" then "a parameter written `_`" else "linear variable '" ++ p ++ "'"
      missing = case bc of
        Nothing -> []
        Just cc -> concat [demandOwnership s (shown p ++ " used " ++ show k ++ " time(s), expected exactly 1") | (p, s) <- owed, let k = M.findWithDefault 0 p cc, k /= 1]
   in (be ++ missing, fmap (\cc -> foldr (M.delete . fst) cc owed) bc)

-- A use of a generic function at a type that owes an answer, checked by its
-- type: the arguments' shapes miss what a callback or an empty list stands for.
useFindings :: LinInfo -> Name -> [Finding]
useFindings li g = case M.lookup (liAt li, g) (usesOf (liUses li)) of
  Nothing -> []
  Just (actual, _)
    | Just i <- loopState g -> concatMap (`demandNoAnswer` loopMessage) (take 1 (drop i actual))
    | Just (ps, _) <- M.lookup g (liSigs li) -> violations li g (bindingsL ps actual)
    | otherwise -> []

-- `Sys.loop` and `Sys.loopWith` copy the state out of each turn: which argument
loopState :: Name -> Maybe Int
loopState g = lookup g [("Sys.loop", 0), ("Sys.loopWith", 1)]
loopMessage :: String
loopMessage = "a loop's state is copied from turn to turn, so it cannot hold a request; answer the request in its own turn, or keep its Reply for later with std/typedactor's `later`"

-- what the callee's body demands of its type variables, against what the call
-- puts in them
violations :: LinInfo -> Name -> M.Map String LShape -> [Finding]
violations li g b = concatMap check (M.findWithDefault [] g (liUnres li))
  where
    check v
      | v == heldVar || isJust (heldOfVar v) || isJust (owesVar =<< copiedVar v) = []
      | Just w <- owesVar v, Just s <- M.lookup w b =
          demandNoAnswer s (unresMessage w)
      | Just w <- copiedVar v, Just s <- M.lookup w b = demandCopyable s ("'" ++ shown ++ "' copies its argument" ++ ofType w ++ " into a message, so it cannot take an owned value there; move it with sendLinear")
      | Just s <- M.lookup v b = demandOwnership s (unresMessage v)
      | otherwise = []
    -- an inferred signature's variable has a number, which says nothing
    ofType v = if take 1 v == "?" then "" else " of type `" ++ v ++ "`"
    -- a module's definition is spelled `name@hash` here
    shown = takeWhile (/= '@') g
    unresMessage v
      | Just (i, _) <- fnVarInfo v = "'" ++ shown ++ "' may call " ++ (if fnVarNested v then "a function inside its argument #" else "its function argument #") ++ show (1 + i)
          ++ " more than once (or never), so it cannot take a single-use closure there (a lambda or partial application that captured a linear value)"
      | otherwise = "'" ++ shown ++ "' duplicates or discards its argument" ++ ofType v ++ ", so it cannot take an owned value there"

-- a closure or partial application that holds an owner is itself
-- single-use; say so, since nothing in its type is linear
closureNote :: LShape -> String
closureNote (LCon "fn" False _) = "; it is a closure or partial application holding a linear value, so it is single-use"
closureNote _ = ""

-- `{s | n = s.n + 1}` on an owned `s`: the update consumes `s` once,
-- and reading `s`'s own fields in the new values is part of that one
-- consumption, as if written `{tok, n} = s; {tok = tok, n = n + 1}`.
-- Reading an unrestricted field copies it.  Reading an owned field
-- takes it out of `s`, so the same update must replace that field (or
-- a record holding it); otherwise the new record would hold it too.
updateOwned :: LinInfo -> M.Map Name LShape -> SExpr -> Name -> LShape -> [([Name], SExpr)] -> LRes
updateOwned li env m v vsh as =
  let rhs = [transformE (takeField v) S.empty e | (_, e) <- as]
      taken = nub [p | e <- rhs, t <- sFree e, Just p <- [takenPath t]]
      owned = [p | p <- taken, isLin (pathShape p vsh)]
      tenv = M.union (M.fromList [(takeName p, pathShape p vsh) | p <- taken]) env
      (be, bc, _) = linSExpr li env m
      updates = map (linSExpr li tenv) rhs
      counts = foldl' plusCnt (Just M.empty) [c | (_, c, _) <- updates]
      uses p = maybe 1 (M.findWithDefault 0 (takeName p)) counts
      moved = [p | p <- owned, uses p >= 1]
      shown p = intercalate "." (v : p)
      covered p = any (\(q, _) -> q `isPrefixOf` p) as
      takeErrs = concat
        [ if uses p > 1
            then demandOwnership (pathShape p vsh) ("record update reads owned field '" ++ shown p ++ "' " ++ show (uses p) ++ " time(s); it can be taken out of '" ++ v ++ "' once")
            else demandOwnership (pathShape p vsh) ("record update takes owned field '" ++ shown p ++ "' out of '" ++ v ++ "' but does not replace it, so the new record would hold it twice; replace '" ++ intercalate "." p ++ "' in the same update")
        | p <- moved, uses p > 1 || not (covered p) ]
      overlapErrs = concat
        [ demandOwnership (pathShape q vsh) ("record update takes owned field '" ++ shown q ++ "' twice, once inside '" ++ shown p ++ "'")
        | p <- moved, q <- moved, p /= q, p `isPrefixOf` q ]
      cleared = foldl' (\s p -> setPath p LU s) vsh moved
      fields = zip (map fst as) [s | (_, _, s) <- updates]
      (errs, result) = foldl' (\(es, old) (path, new) -> let (more, next) = updateOwnership path new old in (es ++ more, next)) ([], cleared) fields
      outer = fmap (\cc -> foldr (M.delete . takeName) cc taken) counts
   in (be ++ concat [e | (e, _, _) <- updates] ++ takeErrs ++ overlapErrs ++ errs, plusCnt bc outer, result)

takeField :: Name -> S.Set Name -> SExpr -> SExpr
takeField v bs e = case e of
  SProj inner path | SVar x <- unmark inner ->
    if x == v && S.notMember v bs
      then SVar (takeName path)
      else maybe e (\p -> SVar (takeName (p ++ path))) (takenPath x)
  _ -> e

takeName :: [Name] -> Name
takeName p = "%take:" ++ intercalate "." p

takenPath :: Name -> Maybe [Name]
takenPath t = splitDots <$> stripPrefix "%take:" t

splitDots :: String -> [String]
splitDots str = case break (== '.') str of
  (a, []) -> [a]
  (a, _ : rest) -> a : splitDots rest

pathShape :: [Name] -> LShape -> LShape
pathShape [] sh = sh
pathShape (f : ps) (LRecS fs _) = maybe LU (pathShape ps) (lookup f fs)
pathShape _ _ = LU

setPath :: [Name] -> LShape -> LShape -> LShape
setPath [] new _ = new
setPath (f : ps) new (LRecS fs open) = LRecS [(g, if g == f then setPath ps new sh else sh) | (g, sh) <- fs] open
setPath _ _ sh = sh

disagreeingM :: Cnt -> Cnt -> M.Map Name Bool
disagreeingM a b = M.filter id (M.intersectionWith (/=) a' b')
  where
    a' = M.unionWith (+) a (M.map (const 0) b)
    b' = M.unionWith (+) b (M.map (const 0) a)

disagreeing :: Cnt -> Cnt -> [Name]
disagreeing a b = M.keys (disagreeingM a b)

checkArm :: LinInfo -> M.Map Name LShape -> LShape -> (SPat, SExpr) -> LRes
checkArm li env sshape (p, body) =
  let binds = bindPat li p sshape
      env' = M.union (M.fromList binds) env
      (es, c, s) = linSExpr li env' body
      linear = [v | (v, sh) <- binds, isLin sh]
      errs = case c of
        Nothing -> []
        Just cc -> concat [demandOwnership (fromMaybe LU (lookup v binds)) ("linear variable '" ++ v ++ "' bound in pattern used " ++ show (M.findWithDefault 0 v cc) ++ " time(s), expected 1") | v <- linear, M.findWithDefault 0 v cc /= 1]
      c' = fmap (\cc -> foldr M.delete cc (map fst binds)) c
   in (wildLinErrs li p sshape ++ es ++ errs, c', s)

linBlock :: LinInfo -> M.Map Name LShape -> [SStmt] -> SExpr -> LRes
linBlock li env [] final = linSExpr li env final
linBlock li env (SBind n [] rhs : rest) final =
  let (e1, c1, sh) = linSExpr li env rhs
      env' = M.insert n sh env
      (e2, c2, shf) = linBlock li env' rest final
      errs = case c2 of
        Nothing -> []
        Just cc | isLin sh, M.findWithDefault 0 n cc /= 1 -> demandOwnership sh ("linear variable '" ++ n ++ "' used " ++ show (M.findWithDefault 0 n cc) ++ " time(s), expected exactly 1" ++ closureNote sh)
        _ -> []
      c2' = fmap (M.delete n) c2
   in (e1 ++ e2 ++ errs, plusCnt c1 c2', shf)
linBlock li env (SBind n ps rhs : rest) final =
  let caps = [(v, s) | v <- sFree rhs, Just s <- [M.lookup v env], isLin s]
      errs = concat [demandOwnership s ("local function '" ++ n ++ "' captures linear variable(s) " ++ show (map fst caps)) | (_, s) <- caps]
      (e2, c2, shf) = linBlock li (M.insert n (if generic then genericLocal else LU) env) rest final
      shapes = paramShapesAt li ps
      -- generic over a parameter of its own: no signature says what it does
      -- with one, so it may not be given a value that owes an answer
      generic = or [v `notElem` map fst (ownVars li) | ps' <- maybe [] pure (M.lookup (liAt li, ps) (paramsOf (liUses li))), v <- concatMap lvars ps']
      inside = fst (linFunction li env (zip ps shapes) rhs)
   in (errs ++ inside ++ e2, c2, shf)
linBlock li env (SBindPat p rhs : rest) final =
  let (e1, c1, sh) = linSExpr li env rhs
      e1w = e1 ++ wildLinErrs li p sh
      binds = bindPat li p sh
      env' = M.union (M.fromList binds) env
      (e2, c2, shf) = linBlock li env' rest final
      linear = [v | (v, s) <- binds, isLin s]
      errs = case c2 of
        Nothing -> []
        Just cc -> concat [demandOwnership (fromMaybe LU (lookup v binds)) ("linear variable '" ++ v ++ "' used " ++ show (M.findWithDefault 0 v cc) ++ " time(s), expected exactly 1") | v <- linear, M.findWithDefault 0 v cc /= 1]
      c2' = fmap (\cc -> foldr M.delete cc (map fst binds)) c2
   in (e1w ++ e2 ++ errs, plusCnt c1 c2', shf)
linBlock li env (SUnit rhs : rest) final =
  let (e1, c1, sh) = linSExpr li env rhs
      e1d = demandOwnership sh "statement discards a linear value -- bind it and consume it (or drop it explicitly)"
      (e2, c2, shf) = linBlock li env rest final
   in (e1 ++ e1d ++ e2, plusCnt c1 c2, shf)

appSpine :: LinInfo -> M.Map Name LShape -> SExpr -> LRes
appSpine li env e =
  let (h, args) = flattenApp e []
      argRes = map (linSExpr li env) args
      argErrs = concat [er | (er, _, _) <- argRes]
      argCnt = foldl' plusCnt (Just M.empty) [c | (_, c, _) <- argRes]
      anyLinArg = any (\(_, _, s) -> isLin s) argRes
      heldShape = closureShape [s | (_, _, s) <- argRes]
      -- the callee's own owner, when its body returns a single-use
      -- closure (heldVar among its obligations)
      selfHeld g = isNothing (M.lookup g env) && heldVar `elem` M.findWithDefault [] g (liUnres li)
   in case h of
        SVar "error" | Nothing <- M.lookup "error" env -> (argErrs, Nothing, LU)
        SVar g ->
          -- a PARTIAL application over linear argument(s) is a
          -- linear PAP: the args are consumed into it (argCnt
          -- already counts them once) and the PAP itself must be
          -- applied exactly once.  A saturated call instantiates the
          -- callee's type variables from the arguments: the result
          -- carries the ownership that went in, and a variable the
          -- callee duplicates or discards may not receive an owner.
          -- Local callbacks shadow globals, just as they do during
          -- inference and execution. A global with the same spelling
          -- cannot supply this callback's result shape or constraints.
          -- A local callable whose arity is known (a function-typed
          -- parameter, a function name or field bound locally) that
          -- receives fewer arguments is a partial application: over
          -- an owner it holds that owner and is single-use.
          let (sh, full, callErrs) = case M.lookup g env of
                Just local | local == genericLocal -> (LU, True, [f | (_, _, s) <- argRes, hasAnswer s, f <- demandOwnership s ("the local function '" ++ localName g ++ "' takes any type, so nothing says that it answers this request; match the request in it, or make it a top-level function")])
                Just local -> (LU, maybe True (length args >=) (callableArity local), [])
                Nothing -> headShape li g [s | (_, _, s) <- argRes]
              self = selfHeld g
              sh2 = if (anyLinArg || self) && not full then closureShape ([s | (_, _, s) <- argRes] ++ [LL | self]) else sh
              (he, hc, _) = linSExpr li env (SVar g)
              -- v1.0 semantics §10 (decided 26 Nov 2026): rendering,
              -- drop and send each counted as a linear value's one use
              -- and released nothing. Refused; a type variable that
              -- reaches them must be instantiated at an unrestricted type.
              shapes = [sh' | (_, _, sh') <- argRes]
              leakErrs = case g of
                _ | isJust (M.lookup g env) -> []
                "str" -> concatMap (`demandOwnership` renderLinear) shapes
                "print" -> concatMap (`demandOwnership` renderLinear) shapes
                "drop" -> concatMap (`demandOwnership` "drop discards a linear value without releasing it; use the type's own consumer (Vector.Lin.free, close, BStr.free, ...)") shapes
                "send" -> concatMap (`demandCopyable` "send copies its message, so a linear value would have two owners; move it with sendLinear") (drop 1 shapes)
                -- std/typedactor's own step from a message that owes an answer
                -- to plain data: the one use, after which it may be copied
                "Handle.message" -> concatMap (`demandCopyable` "Handle.message takes plain data: this value owns a resource") shapes
                "keep" | any hasAnswer shapes -> concatMap (`demandOwnership` "keep copies a Reply, which then nobody counts; keep one for a later turn with std/typedactor's `later`") shapes
                _ | Just i <- loopState g -> concatMap (`demandNoAnswer` loopMessage) (take 1 (drop i shapes))
                -- ARC amendment A2: the message must be deeply immutable, so
                -- neither a Vector nor anything holding one (or any other
                -- linear value) is shared
                _ | g == "sendFrozen" -> concatMap (`demandOwnership` (g ++ " shares its message without copying it and the receiver reads it while the sender keeps running, so it must be deeply immutable: a linear value (a Vector, or anything holding one) is refused; move it with sendLinear, or send a copy")) (drop 1 shapes)
                _ -> []
           in (argErrs ++ callErrs ++ he ++ leakErrs, plusCnt hc argCnt, sh2)
        _ ->
          -- an expression head (a case choosing a function, an
          -- application returning one, a lambda): when its arity is
          -- unknown, whatever owners the arguments hand it may be held
          -- by the result, which is then single-use
          let (he, hc, hs) = linSExpr li env h
              arity = case h of
                SLam ps _ -> Just (length ps)
                _ -> callableArity hs
              partial = maybe True (length args <) arity
           in (argErrs ++ he, plusCnt hc argCnt, if anyLinArg && partial then heldShape else LU)

flattenApp :: SExpr -> [SExpr] -> (SExpr, [SExpr])
flattenApp (SApp f a) acc = flattenApp f (a : acc)
flattenApp (SMark _ f) acc@(_ : _) = flattenApp f acc
flattenApp f acc = (f, acc)

headShape :: LinInfo -> Name -> [LShape] -> (LShape, Bool, [Finding])
headShape li g argShapes
  | Just (retSh, fields) <- M.lookup g (liConSh li),
    Just ar <- M.lookup g (liConAr li) =
      (if nargs == ar then substL (bindingsL fields argShapes) LU retSh else LU, nargs >= ar, stored)
  | Just (ps, r) <- M.lookup g (liSigs li) =
      let b = bindingsL ps argShapes
          required = M.findWithDefault [] g (liUnres li)
          violated = violations li g b
          -- a result whose type owes an answer does so even where the
          -- arguments' shapes do not show it (see useFindings)
          byType = case M.lookup (liAt li, g) (usesOf (liUses li)) of
            Just (_, t) | hasAnswer t -> inSignature li t
            _ -> LU
          result known = if hasAnswer known then known else joinLShape byType known
          total = length ps + fnResultArity r
          -- what the result's nested function positions hold: what
          -- the body showed it keeps there (an owner of its own, or
          -- the arguments for those symbolic owners)
          owners = [LL | heldVar `elem` required] ++ [s | r0 <- required, Just v <- [heldOfVar r0], Just s <- [M.lookup v b], isLin s]
          -- one symbolic owner is the value itself (a callable passed
          -- through): kept as it is, so it joins with the arm that
          -- returns it directly
          heldShape' = case owners of
            [o] | not (hardLin o) -> o
            _ -> closureShape owners
          b' = M.insert heldVar heldShape' b
       in (if nargs == length ps then result (substL b' LU r) else LU, nargs >= total, violated)
  | otherwise = (LU, True, [])
  where
    nargs = length argShapes
    -- a single-use closure in a function-typed field is lost to the
    -- constructed value's type: refused (constrains a callable
    -- parameter of the enclosing function instead, when symbolic)
    stored = case M.lookup g (liConFnFields li) of
      -- each function-typed position on its own: joining two
      -- unrestricted callables of different arity is not an owner
      Just templates
        | held@(_ : _) <- [a | (v, a) <- concat (zipWith matchL templates argShapes), v == fieldVar, isLin a] ->
            concatMap (`demandOwnership` storedMessage) held
      _ -> []
    storedMessage = "constructor '" ++ g' ++ "' cannot store a single-use closure (a lambda or partial application that captured a linear value) in a function-typed field: the field's type cannot say it is single-use; pass the owner as its own field instead"
      -- (the constructor's spelling without its module hash)
      where g' = takeWhile (/= '@') g

globalShape :: LinInfo -> Name -> LShape
globalShape li v
  | Just (ps, _) <- M.lookup v (liSigs li), null ps, heldVar `elem` M.findWithDefault [] v (liUnres li) = closureShape [LL]
  | Just (ps, r) <- M.lookup v (liSigs li), null ps = eraseVars r
  | Just (ps, r) <- M.lookup v (liSigs li) = fnResultShape (length ps + fnResultArity r)
  | Just (r, as) <- M.lookup v (liConSh li), null as = eraseVars r
  | otherwise = LU
