{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Intent: Native FP-RISC and Sol call checkLinearity on the inferred surface
-- program. Each returning path must use each linear owner exactly once.
-- linSExpr counts uses. A definition that copies or loses a generic value
-- requires plain data there. A callback used twice cannot hold an owner.
-- These requirements propagate from callees to callers until they stabilize.
--
-- Frontend.LinearTypes identifies owning types, Ownership.Shape tracks
-- what a value holds, and Ownership.Primitives describes calls without
-- bodies. The check decides acceptance before rewriting the program.
module Frontend.Linearity
  (LinInfo(..), LinearityResult, checkLinearity, linearityDiagnostics, linearityConstraints,
   shapeOfTyIn, buildLinInfo, builtinConSh,
   conFields, Cnt, LRes, lcheck, wildLinErrs, bindPat, linExpr) where

import Compiler.VectorLayout ( VectorBuilder(..), builderName, builderRuntimeName, isLayoutParameter )
import Core.Syntax ( Name )
import qualified Diagnostic.Syntax as Diagnostic
import Source.Span (SourceOffset(..))
import Data.List ( foldl', intercalate, isPrefixOf, nub, sort, stripPrefix )
import Data.Maybe ( fromMaybe, isJust, isNothing, mapMaybe )
import Frontend.LinearTypes ( owners )
import Frontend.Paths ( shapeTyTable )
import Frontend.Syntax
    ( Ty(..),
      STop(TAlias, TSig, TType),
      SGuard(GPat, GBool),
      SPat(..),
      SStmt(SBindPat, SBind, SUnit),
      Seg(SegExpr),
      SExpr(..) )
import Frontend.Traverse ( bindsFunction, functionKey, guardedCase, isCoveredArm, isFallthrough, mentioned, sFree, sourceGroups, tellApart, transformE, unmark )
import Ownership.Primitives ( callsOnce, givenTo, isListed, renderLinear )
import Ownership.Shape
import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as M
import qualified Data.Set as S


--------------------------------------------------------------------------------
-- Linearity checker (static, pre-desugar).
--------------------------------------------------------------------------------

-- liUnres: per function, the type variables of its signature that its body
-- duplicates or discards, so a call may not instantiate them with an owner.
-- Derived from the bodies by lcheck itself (a fixpoint, callees first).
data LinInfo = LinInfo
  { -- the types that own something (Frontend.LinearTypes)
    liOwners :: Owners,
    liSigs :: M.Map Name ([LShape], LShape),
    liConSh :: M.Map Name (LShape, [LShape]),
    liUnres :: M.Map Name [Name],
    -- The names with a definition here. What such a function does is read off its
    -- body; of any other in liSigs only the type is known (Ownership.Primitives).
    liDefined :: S.Set Name,
    -- what inference recorded about the program, and the definition and source mark
    -- being checked, which key that record
    liUses :: Uses,
    liAt :: At,
    -- where uses under one mark are told apart: which one this is, and what
    -- there is under each (Frontend.Traverse.tellApart)
    liNth :: Int,
    liApart :: Maybe (M.Map (Maybe SourceOffset, Name) [Bool]),
    -- the definition's type variables, from inference's names for them to those
    -- of its signature; every variable of the functions around this point (any
    -- other is a called function's own); and the clauses that a guard of a local
    -- function falls through to: what they use, and their value
    liOwn :: M.Map Name LShape,
    liScope :: S.Set Name,
    liFallthrough :: M.Map Name (Maybe Cnt, LShape),
    -- the shape of every global name, given the constraints in liUnres
    liGlobals :: M.Map Name LShape,
    -- Only actual entry points lose their result. Ordinary nullary
    -- definitions can legitimately construct a fresh owner at each use.
    liDiscarded :: S.Set Name
  }

-- A NAMED record type (`Cols = Record { xs : Vector Int, ... }`, a TShape) is the
-- record it names: its owned fields are owned through a declared signature
-- exactly as they are through an inferred one or a record type spelled out
-- in the signature.  Without this a declared `Cols -> Cols` was a hole: the
-- name resolved to an unrestricted constructor and the vectors inside were
-- invisible to the checker (docs/2026-10-19-STD-SUITE-REPAIRS.md).
shapeOfTyIn :: Owners -> M.Map Name [(Name, Ty)] -> Ty -> LShape
shapeOfTyIn types shapes = go S.empty
  where
    go seen = \case
      TTup ts -> LTupS (map (go seen) ts)
      TCon n [] | Just fs <- M.lookup n shapes, n `S.notMember` seen -> LRecS [(f, go (S.insert n seen) t) | (f, t) <- fs] False
      TCon n as -> ofType types n (map (go seen) as)
      TVarT v -> LVar v
      TArrT a b -> let (ps, r) = arrows b in LFn Unknown [] (map (go seen) (a : ps)) (go seen r)
      TVApp _ _ -> LU
      TRecT fs row -> LRecS [(f, go seen t) | (f, t) <- fs] (isJust row)
      TOther -> LU
    arrows = \case
      TArrT a b -> let (ps, r) = arrows b in (a : ps, r)
      t -> ([], t)

buildLinInfo :: [STop] -> LinInfo
buildLinInfo tops = LinInfo types sigs conSh M.empty S.empty noUses (Nothing, Nothing) 0 Nothing M.empty S.empty M.empty M.empty (S.singleton "main")
  where
    types = owners tops
    -- TAlias resolves here too (the sol profile's module aliasing):
    -- an alias of a linear type is linear, and its constructors carry
    -- the target's shapes/arities
    aliases = [(t, tgt) | TAlias t tgt <- tops]
    sigs = M.fromList [(n, signature (function Unknown [] (map sh ps) (sh r))) | TSig n (ps, r) _ <- tops]
    -- a constructor of a generic type makes `T a b` with its parameters
    -- symbolic; the fields are the declared field types, parameters symbolic
    conSh0 = M.union
      (M.fromList [(c, (ofType types t (map LVar params), map sh tys)) | TType t _ params cs <- tops, (c, tys) <- cs])
      builtinConSh
    conSh = foldl' (\m (t, tgt) -> maybe m (\e -> M.insert t e m) (M.lookup tgt m)) conSh0 aliases
    sh = shapeOfTyIn types (shapeTyTable tops)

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

-- the fields a constructor pattern binds, instantiated from the scrutinee's
-- shape.  A scrutinee whose structure is unknown but owned (a plain LL,
-- reached by a join) is taken to own every generic field (matchL).
conFields :: LinInfo -> Name -> LShape -> Maybe [LShape]
conFields li c s = do
  (retSh, args) <- M.lookup c (liConSh li)
  pure (map (substL (bindingsL [retSh] [s]) (partOf s)) args)

type Cnt = M.Map Name Int

-- An expression reports findings, uses of outer owners and the result shape.
-- Nothing means control never returns (e.g. error). Just M.empty returns
-- without consuming anything, so a later expression still owes every use.
type LRes = ([Finding], Maybe Cnt, LShape)

-- The unrestricted-variable constraints come from the bodies and from the
-- calls those bodies make, so they are computed to a fixpoint: each definition
-- is checked against the constraints known so far, and again when one that it
-- uses gains some. The errors of its last check are the answer.
data LinearityResult = LinearityResult [Diagnostic.Diagnostic] (M.Map Name [Name])
linearityDiagnostics :: LinearityResult -> [Diagnostic.Diagnostic]
linearityDiagnostics (LinearityResult ds _)=ds
linearityConstraints :: LinearityResult -> M.Map Name [Name]
linearityConstraints (LinearityResult _ constraints)=constraints
checkLinearity :: LinInfo -> [STop] -> LinearityResult
checkLinearity li tops = LinearityResult (clashes ++ concatMap fst results) constraints
  where
    (results, constraints) = go start (map (uncurry (checkDefinition start)) definitions)
    start = withGlobals li {liDefined = liDefined li `S.union` defined}
    -- the handle types' parameter is not a value held (Ownership.Shape.handleTypes)
    clashes = [Diagnostic.diagnostic Diagnostic.LinearityError Nothing ("type " ++ t ++ " has the name of the built-in actor handle type: choose another name")
              | TType t _ (_ : _) _ <- tops, t `elem` handleTypes]
    -- Each round unions obligations into the old table. The functions and
    -- shape variables are finite, so strict growth terminates. A fixed round
    -- cap could return incomplete ownership evidence for a long wrapper chain.
    go known checked
      | M.null grown = (checked, table)
      | otherwise = go next (zipWith3 again [0 ..] definitions checked)
      where
        table = M.unionWith merge (liUnres known) (M.fromListWith merge [(n, vs) | ((n, _), (_, vs@(_ : _))) <- zip definitions checked])
        grown = M.differenceWith (\now before -> if now == before then Nothing else Just now) table (liUnres known)
        next = known {liUnres = table, liGlobals = Lazy.union (Lazy.mapWithKey (\g _ -> globalShape next g) grown) (liGlobals known)}
        users = S.fromList (concat (M.elems (M.intersectionWith const usedBy grown)))
        again i (n, clauses) before = if i `S.member` users then checkDefinition next n clauses else before
    merge a b = sort (nub (a ++ b))
    usedBy = M.fromListWith (++) [ (g, [i]) | (i, (_, clauses)) <- zip [0 :: Int ..] definitions
                                            , g <- S.toList (S.intersection defined (foldMap (\(_, gs, b) -> foldMap mentioned (b : map guarded gs)) clauses))]
    guarded = \case GBool e -> e; GPat _ e -> e
    defined = S.fromList (map fst definitions)
    definitions = sourceGroups tops

-- Compatibility projections. Compiler consumers keep diagnostics/constraints
-- coupled in the named result and never inspect encoded string markers.
lcheck :: LinInfo -> [STop] -> [String]
lcheck li=map Diagnostic.renderLegacyDiagnostic . linearityDiagnostics . checkLinearity li

-- A definition's errors and the constraints its clauses put on its variables.
checkDefinition :: LinInfo -> Name -> [([SPat], [SGuard], SExpr)] -> ([Diagnostic.Diagnostic], [Name])
checkDefinition li n clauses
  | Unsettled `elem` found, isNothing (liApart li) =
      let (apart, places) = tellApart clauses
       in checkDefinition li {liApart = Just (M.mapKeys (fmap written) places)} n apart
  | otherwise =
  ( [Diagnostic.inDefinition n (Diagnostic.diagnostic Diagnostic.LinearityError offset message) | Violation offset message <- found],
    sort (nub [v | RequireUnrestricted v <- found]) )
  where
    found = concatMap checkClause clauses
    -- inference's names for a definition's type variables, to those of its
    -- signature
    own = foldr (M.union . toSignature) M.empty (M.findWithDefault [] n (bodiesOf (liUses li)))
      where toSignature t = bindingsL [t] [uncurry (function Unknown []) (M.findWithDefault ([], LU) n (liSigs li))]

    checkClause (pats0, g, body0) =
      -- A clause may bind fewer parameters than its signature declares
      -- (`at t = fn n -> ...` for `Token -> Int -> Int`): the parameters
      -- it does bind still carry their shapes.  A guardless clause whose
      -- body is a lambda binds the lambda's parameters as its own
      -- (`twice = fn f -> (f 0, f 1)` is `twice f = (f 0, f 1)`), so a
      -- callable parameter of a lambda-bodied definition is checked too.
      let (pats, body) = if null g then absorb pats0 body0 else (pats0, body0)
          absorb ps b = case unmark b of
            SLam xs inner -> absorb (ps ++ map PVar xs) inner
            _ -> (ps, b)
          (params, result) = M.findWithDefault ([], LU) n (liSigs li)
          (paramShapes, left) = splitAt (length pats) (params ++ replicate (length pats - length params) LU)
          here = li {liAt = (Just n, Nothing), liOwn = own, liScope = variables (result : params)}
          lin' = linSExpr here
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
          -- Check what actually escapes, before applying any remaining
          -- parameters. An unapplied closure can itself hold an owner.
          discarded = concat
            [ demandOwnership (eraseVars bodyShape) (label ++ " discards a linear value" ++ consumeIt)
            | isJust bc, S.member n (liDiscarded li)
            , let label = if n == "main" then "returning from main" else "this statement" ]
          -- where the clause leaves parameters, its body is the function
          -- that takes them, and asks of them what that one does
          (leftErr, value) = apply here ("'" ++ sourceName n ++ "'") bodyShape left
          -- a body that returns a single-use closure where the signature
          -- has a function type (an owner it created or holds itself,
          -- not one a caller handed it) makes every result single-use
          heldErr = [RequireUnrestricted heldVar | heldAt result value]
            ++ [RequireUnrestricted (heldOf v) | v <- heldVarsAt result value]
            ++ [RequireUnrestricted (if null pats then heldItself else heldVar) | not (null left), hardLin bodyShape]
            ++ [RequireUnrestricted (heldOf v) | not (null left), v <- lvars bodyShape, isMade v]
          -- what each function in the result asks of what it will be given, and
          -- whether it makes an owner of its own
          resultErr = concat
            [ [f | f@(RequireUnrestricted _) <- fst (apply here "a result" function' qs)]
                ++ [RequireUnrestricted (if hardLin o then heldVar ++ '@' : resultAt path else v) | o <- makes function', v <- if hardLin o then [heldVar] else lvars o]
              | (path, qs, function') <- functionsAt result value ]
          -- the variables a call of this definition binds, and what its result
          -- holds; any other belongs to a function inside
          known v = v `elem` [heldVar, heldItself] || isPrefixOf (heldVar ++ "@") v || fromMaybe (demanded v) (heldOfVar v) `S.member` liScope here
          linear = [v | (v, s) <- M.toList genv, isLin s]
          guardUsed = M.keys (M.filter (> 0) gc)
          guardErr = concat [demandOwnership (M.findWithDefault LU v genv) ("guard uses linear variable(s) " ++ show guardUsed ++ " (guards may re-evaluate on fallthrough)") | v <- guardUsed]
          useErrs = case bc of
            Nothing -> []
            Just c -> concat [demandUse (M.findWithDefault LU v genv) (usedTimes ("linear variable '" ++ v ++ "'") (M.findWithDefault 0 v c)) (M.findWithDefault 0 v c) | v <- linear, M.findWithDefault 0 v c /= 1]
       in distinct [f | f <- wildErrs ++ ge ++ be ++ discarded ++ guardErr ++ useErrs ++ leftErr ++ heldErr ++ resultErr, case f of RequireUnrestricted v -> known v; _ -> True]
      where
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
  PWild -> demandOwnership s ("a linear value is DISCARDED by `_`" ++ consumeIt)
  PTup ps -> case s of
    LTupS ss | length ss == length ps -> concat (zipWith (wildLinErrs li) ps ss)
    _ -> concatMap (\q -> wildLinErrs li q (partOf s)) ps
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
    _ -> [(f, partOf s) | f <- fs]
  PTup ps -> case s of
    LTupS ss | length ss == length ps -> concat (zipWith (bindPat li) ps ss)
    _ -> concatMap (\q -> bindPat li q (partOf s)) ps
  PCon c ps -> case conFields li c s of
    Just argShapes | length argShapes == length ps -> concat (zipWith (bindPat li) ps argShapes)
    _ -> concatMap (\q -> bindPat li q (partOf s)) ps

-- what to do with an owner that a pattern or a statement would lose. Not `drop`, which
-- refuses one as well (Ownership.Primitives).
consumeIt :: String
consumeIt = " -- bind it and give it to its type's own consumer (Vector.Lin.free, close, ...)"

-- the message for comparing an owner with (==) or (!=)
compareLinear :: Name -> String
compareLinear op = "(" ++ op ++ ") counts as a linear value's one use and releases nothing; give its type a comparison that hands both back, (Bool, T, T)"

-- The message for an owner in what a Sol statement answers to a name
-- (`x = > e.`). The statement runs once, and its answer is one value for every
-- later statement; a constant is evaluated at each use, and makes a new one.
keptLinear :: String
keptLinear = "a statement's result is kept, and later statements can use it any number of times, so it cannot hold a linear value; use the value in the statement that makes it, and answer plain data"

-- one expression, outside any definition
linExpr :: LinInfo -> M.Map Name LShape -> SExpr -> LRes
linExpr = linSExpr . withGlobals

-- Helpers

plusCnt :: Maybe Cnt -> Maybe Cnt -> Maybe Cnt
plusCnt (Just a) (Just b) = Just (M.unionWith (+) a b)
plusCnt _ _ = Nothing

-- The scrutinee runs once. Only one arm runs, so its counts can stand for
-- the whole choice only if all returning arms agree on each linear owner.
joinBranches :: M.Map Name LShape -> String -> LRes -> [LRes] -> LRes
joinBranches env message (se, sc, _) arms =
  let errs = se ++ concat [es | (es, _, _) <- arms]
      live = [(c, s) | (_, Just c, s) <- arms]
      agree c0 c =
        let names = disagreeing c0 c
         in concat [demandOwnership (M.findWithDefault LU v env) (message ++ show names) | v <- names]
   in case live of
        [] -> (errs, Nothing, LU)
        (c0, s0) : rest ->
          (errs ++ concatMap (agree c0 . fst) rest, plusCnt sc (Just c0), foldl' joinLShape s0 (map snd rest))

-- Mirror the cases in Frontend.Desugar. In `ok or error "stop"`, the
-- skipped arm is the only way to reach the next expression. Treating the
-- operands as a sequence would hide a missing or duplicate use there.
shortCircuit :: M.Map Name LShape -> Name -> LRes -> LRes -> LShape -> LRes
shortCircuit env op source taken skipped =
  joinBranches env ("the right side of '" ++ op ++ "' may be skipped, so it cannot consume linear variable(s) ")
    source [taken, ([], Just M.empty, skipped)]

linSExpr :: LinInfo -> M.Map Name LShape -> SExpr -> LRes
linSExpr li env = \case
  SMark offset e | offset < 0 -> linSExpr li {liNth = negate offset} env e
                 | otherwise -> marked li offset (\at -> linSExpr at env e)
  SVar v -> applyName li env v []
  SInt _ -> ([], Just M.empty, LU)
  SStrI segs ->
    let rs = [linSExpr li env e | SegExpr e <- segs]
        rendered = concat [demandOwnership sh renderLinear | (_, _, sh) <- rs]
     in (concat [e | (e, _, _) <- rs] ++ rendered, foldl' plusCnt (Just M.empty) [c | (_, c, _) <- rs], LU)
  e@SApp {} -> applyTo li env e []
  SBin "|>" a f -> linSExpr li env (SApp f a)
  SBin "::" a b -> linSExpr li env (SApp (SApp (SVar "Cons") a) b)
  SBin "!" a b -> linSExpr li env (SApp (SApp (SVar "!") a) b)
  SBin op a b | op `elem` ["and", "or"] ->
    shortCircuit env op (linSExpr li env a) (linSExpr li env b) LU
  SBin "|>?" a f ->
    let source@(_, _, s1) = linSExpr li env a
        (payload, failure) = result s1
        (e2, c2, s2) = applyTo li env f [payload]
        (value, failure') = result s2
        result = \case
          LCon "Result" _ [x, e] -> (x, e)
          s -> (s, if hardLin s then s else LU)
        -- Err forwards its payload without constructing or calling f.
        skipped = lcon "Result" [LU, failure]
        applied = (e2, c2, lcon "Result" [value, failure'])
     in shortCircuit env "|>?" source applied skipped
  SBin ">>" a b ->
    let (e1, c1, s1) = linSExpr li env a; (e2, c2, s2) = linSExpr li env b
        e1d = demandOwnership s1 ("(>>) discards a linear value" ++ consumeIt)
     in (e1 ++ e1d ++ e2, plusCnt c1 c2, s2)
  SBin op a b ->
    let (e1, c1, s1) = linSExpr li env a; (e2, c2, s2) = linSExpr li env b
        compared = concat [demandOwnership s (compareLinear op ++ closureNote s) | op `elem` ["==", "!="], s <- [s1, s2]]
     in (e1 ++ e2 ++ compared, plusCnt c1 c2, LU)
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
  SLam ps body -> linFunction li env Nothing ps body
  SCase scrut arms ->
    let source@(_, _, sshape) = linSExpr li env scrut
     in joinBranches env "case branches disagree on use of linear variable(s) " source (map (checkArm li env sshape) arms)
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

-- check what stands inside a source mark
marked :: LinInfo -> Int -> (LinInfo -> LRes) -> LRes
marked li offset check =
  let (findings, count, shape) = check li {liAt = (fst (liAt li), Just (SourceOffset offset))}
   in (map (atFinding (SourceOffset offset)) findings, count, shape)

-- A lambda or a local function.
--
-- It may CAPTURE linear values: defining it consumes them (they live in the
-- closure now), the body must use each exactly once, and the closure itself
-- becomes LINEAR -- one application, enforced by the same counting as any LL
-- value. (Runtime: the PAP carries the handle; the saturating apply hands it
-- on.  A never-applied linear closure strands its handle -- consumed, not
-- unsafe.)
--
-- Its parameters are used once like a definition's. What the body asks of a
-- variable that is the function's own (a type variable of a generic local
-- function, what a parameter holds) stays with the function, for the calls to
-- meet; what it asks of one from around is asked there.
linFunction :: LinInfo -> M.Map Name LShape -> Maybe Name -> [Name] -> SExpr -> LRes
linFunction li env name ps body = (outer, count, LFn (Known asks) (nub (concatMap (ownersIn . snd) captured)) shapes value)
  where
    (shapes, given) = functionType li ps body
    params = zip ps shapes
    inside = li {liScope = liScope li <> variables (fromMaybe LU given : shapes)}
    (found, used, returned) = linSExpr inside (M.union (M.fromList params) env) body
    value = maybe returned (`withFunctions` returned) given
    captured = [(v, s) | v <- sFree body, v `notElem` ps, Just s <- [M.lookup v env], isLin s]
    -- a body that always fails owes nothing, but the closure is made
    count = Just (maybe (M.fromList [(v, 1) | (v, _) <- captured]) (`M.withoutKeys` S.fromList ps) used)
    miscounted = case used of
      Nothing -> []
      Just cc ->
        concat [demandUse s ("lambda body uses linear capture '" ++ v ++ "' " ++ show k ++ " time(s), expected exactly 1") k
          | (v, s) <- captured, let k = M.findWithDefault 0 v cc, k /= 1]
          ++ usedOnce (\p k -> usedTimes (shownParameter p) k) params cc
    shownParameter p = if "_$" `isPrefixOf` p then "a parameter written `_`" else "linear variable '" ++ p ++ "'"
    (outer, asked) = foldr place ([], []) (found ++ miscounted)
      where
        place f (out, own) = case f of
          RequireUnrestricted v
            | demanded v `S.member` liScope li -> (f : out, own)
            | demanded v `S.member` liScope inside -> (out, v : own)
            | otherwise -> (out, own)
          _ -> (f : out, own)
    who = maybe "a lambda" (\n -> "'" ++ localName n ++ "'") name
    asks = [Demand v (if callable (demanded v) then mayCall who v else duplicates who shapes value (demanded v) "") | v <- distinct asked]

-- What a lambda or a local function takes, by the type inference gave it, and
-- what it gives back, if there is such a type. Elaboration's layouts come first.
functionType :: LinInfo -> [Name] -> SExpr -> ([LShape], Maybe LShape)
functionType li ps body = case recorded of
  Just (LFn _ _ qs r) | length qs >= length visible ->
    let (taken, left) = splitAt (length visible) qs
        own l = callables l taken
        -- a name that no function around has: a body without a mark of its own
        -- shares the one around it
        free l = all (`S.notMember` liScope li) (filter callable (concatMap varsIn (own l)))
     in (layouts ++ own (until free (++ "'") (maybe "" (show . offsetCharacters) mark)), Just (function Unknown [] left r))
  _ -> (map (const LU) ps, Nothing)
  where
    key@(mark, _, visible) = functionKey (snd (liAt li)) ps body
    layouts = [LU | p <- ps, isLayoutParameter p]
    recorded = foldr1 joinLShape . map (inSignature li) <$> M.lookup (fst (liAt li), key) (functionsOf (liUses li))

-- a recorded type, with the definition's own type variables in the names that
-- its signature gives them
inSignature :: LinInfo -> LShape -> LShape
inSignature li = substBy (\v -> M.findWithDefault (LVar v) v (liOwn li))

-- a native build spells a local function `$localVector.NAME.SITE`; a module's
-- definition is `NAME@HASH`, and a member of its structure `NAME@HASH.MEMBER`
localName, sourceName :: Name -> String
localName g = maybe g (reverse . drop 1 . dropWhile (/= '.') . reverse) (stripPrefix "$localVector." g)
sourceName g = let (name, hash) = break (== '@') g in name ++ dropWhile (/= '.') hash

-- the new owners among these that were not used exactly once; one that a later
-- variable of the same name hides was not used at all
-- "WHAT used K time(s), expected exactly 1". What to do about it is added by
-- Ownership.Shape.demandUse, after the note on why the value is linear.
usedTimes :: String -> Int -> String
usedTimes what k = what ++ " used " ++ show k ++ " time(s), expected exactly 1"

usedOnce :: (Name -> Int -> String) -> [(Name, LShape)] -> Cnt -> [Finding]
usedOnce message vs cc = concat
  [ demandUse s (message v k) k
  | (i, (v, s)) <- zip [1 ..] vs, isLin s,
    let k = if v `elem` map fst (drop i vs) then 0 else M.findWithDefault 0 v cc, k /= 1 ]

-- the variables of these shapes, and what the functions in them make
variables :: [LShape] -> S.Set Name
variables shapes = S.fromList (concatMap varsIn shapes ++ parameterVars shapes)

-- keep the first of each
distinct :: Ord a => [a] -> [a]
distinct = go S.empty
  where
    go _ [] = []
    go seen (x : xs)
      | x `S.member` seen = go seen xs
      | otherwise = x : go (S.insert x seen) xs

--------------------------------------------------------------------------------
-- Application
--------------------------------------------------------------------------------

-- What a function gives for these arguments. The head can be a name, an
-- application, or any other expression with a function for its value.
applyTo :: LinInfo -> M.Map Name LShape -> SExpr -> [LShape] -> LRes
applyTo li env h args = case h of
  SMark offset e | offset < 0 -> applyTo li {liNth = negate offset} env e args
                 | otherwise -> marked li offset (\at -> applyTo at env e args)
  -- inference gave a vector builder its layout: the rest is as it was written
  SApp f _ | SVar v <- unmark f, written v /= v -> applyTo li env f args
  SApp f x ->
    let (e1, c1, s1) = linSExpr li env x
        (e2, c2, s2) = applyTo li env f (s1 : args)
     in (e1 ++ e2, plusCnt c1 c2, s2)
  SVar v -> applyName li env (written v) args
  _ ->
    let (e1, c1, f) = linSExpr li env h
        (e2, s2) = apply li "this function" f args
     in (e1 ++ e2, c1, s2)

-- a name as it was before inference gave a vector builder its layout
written :: Name -> Name
written v = fromMaybe v (lookup v [(builderRuntimeName b, builderName b) | b <- [BuildFromList, BuildMap]])

-- The same for a name, which with no arguments is used as a value. A local
-- name hides a global one, as it does in inference and at run time.
applyName :: LinInfo -> M.Map Name LShape -> Name -> [LShape] -> LRes
applyName li env v args
  | Just (count, value) <- M.lookup v (liFallthrough li) = ([], count, value)
  | Just s <- M.lookup v env =
      let (found, value) = applyUse li (localName v) v s args
       in (found, Just (if isLin s then M.singleton v 1 else M.empty), value)
  | v == "error", not (null args) = ([], Nothing, LU)
  -- what a Sol statement answered (`x = > e.`), as its thunk gives it
  | v == "Stmt.result", [_, thunk] <- args =
      let (found, value) = apply li "a statement" thunk [LU]
       in (found ++ demandOwnership (eraseVars value) (keptLinear ++ closureNote value), Just M.empty, value)
  | otherwise =
      let (found, value) = applyUse li (sourceName v) v global args
       in (found ++ answers ++ [x | hasAnswer typed || not (null answers), x <- unsettled li uses], Just M.empty, if hasAnswer value then value else joinLShape typed value)
  where
    -- a type that owes an answer says so even where the arguments' shapes miss
    -- it: what a callback or an empty list stands for
    uses = usesHere li v
    global = M.findWithDefault LU v (liGlobals li)
    answers = case global of
      LFn (Known asks@(_ : _)) _ _ _ -> [x | use <- uses, let b = M.filter hasAnswer (atUse global use), ask <- asks, x <- met b ask]
      _ -> []
    typed = foldl' joinLShape LU [t | use <- uses, let t = resultOf use, hasAnswer t]
    resultOf use = case use of
      LFn _ _ ps r | length ps == length args -> r
      _ | null args -> use
      _ -> LU

-- the type of this use of a name, or those of all its uses under the mark being
-- checked where this one is not told apart from the others
usesHere :: LinInfo -> Name -> [LShape]
usesHere li v = case M.lookup (liAt li) =<< M.lookup v (usesOf (liUses li)) of
  Nothing -> []
  Just types -> map (inSignature li) $ case M.lookup (snd (liAt li), v) =<< liApart li of
    Just places@(local : _) | length places == length types, all (== local) places -> [types !! liNth li]
    _ -> nub types

-- something depends on the type of this use, which can be any of these
unsettled :: LinInfo -> [LShape] -> [Finding]
unsettled li uses = [Unsettled | _ : _ : _ <- [uses], isNothing (liApart li)]

-- Apply a value that has this name. Where it is given all it takes, the
-- arguments say what its type variables are: their shapes know more than their
-- types (an empty list, a value from `keep`). Its type at this use says the rest.
-- That is all of them for a function that is passed on, or given only some of its
-- arguments: it will meet the others elsewhere. Of a type that only the result
-- has there is no value yet, but a function in the result may be given one.
applyUse :: LinInfo -> String -> Name -> LShape -> [LShape] -> ([Finding], LShape)
applyUse li shown v f args = case f of
  LFn (Known asks) held ps r
    | any open (if waits then varsIn f else [demanded w | Demand w _ <- asks] ++ concatMap varsIn (functionsIn r)),
      uses@(_ : _) <- usesHere li v ->
        let settled use = (concatMap (met b) asks, LFn (Known (concatMap left asks)) held (map known ps) (inResult r))
              where
                b = M.filterWithKey (\w _ -> open w) (atUse f use)
                known = if waits then at named else at b
                left = if waits then asksOf named else asksOf b
                -- a type does not say what a function holds: what meets it will,
                -- as it will for a function in the result
                named = M.mapWithKey (`calledAs` 0) b
                inResult = eachFunction (const later) . if waits then known else id
                later s = case s of
                  LFn (Known theirs) holds qs t -> LFn (Known (concatMap (asksOf named) theirs)) (nub (concatMap (ownersIn . at named) holds)) (map (at named) qs) (at named t)
                  _ -> known s
                at types = substBy (\w -> M.findWithDefault (LVar w) w types)
                asksOf types ask@(Demand w message) = case M.lookup (demanded w) types of
                  Just s -> [Demand (onVariable (const h) w) message | h <- lvars s, callable h]
                  Nothing -> [ask]
            results = [(found ++ more, value) | use <- uses, let (found, f') = settled use, let (more, value) = apply li who f' args]
         in (unsettled li uses ++ concatMap fst results, foldr1 joinLShape (map snd results))
    where
      waits = length args < length ps
      byArgs = bindingsL ps args
      open w = not (callable w) && w `S.notMember` liScope li && w `M.notMember` byArgs
  _ -> apply li who f args
  where who = "'" ++ shown ++ "'"

-- what the variables of a definition are where it has this type
atUse :: LShape -> LShape -> M.Map Name LShape
atUse f use = bindingsL [case f of LFn (Known _) _ [] r -> r; _ -> f] [use]

apply :: LinInfo -> String -> LShape -> [LShape] -> ([Finding], LShape)
apply li who f args = case f of
  LFn (Known asks) held [] r -> apply li who (snd (applyKnown li who asks held [] r [])) args
  _ | null args -> ([], f)
  LFn _ _ [] _ -> (calledFreely who args, LFn Unknown (resultHolds f args) [] LU)
  LFn body held ps r
    | (now@(_ : _), later@(_ : _)) <- splitAt (length ps) args ->
        let (e1, s1) = apply li who f now
            (e2, s2) = apply li who s1 later
         in (e1 ++ e2, s2)
    | otherwise -> case body of
        Unknown -> applyUnknown who held ps r args
        Known asks -> applyKnown li who asks held ps r args
  -- nothing is known of what it takes: the result may hold what it was given
  _ -> (calledFreely who args, if any isLin args then holder args else LU)

-- A parameter, or a field, of function type. A function in its result may hold
-- any owner it had.
applyUnknown :: String -> [LShape] -> [LShape] -> LShape -> [LShape] -> ([Finding], LShape)
applyUnknown who held ps r args = (calledFreely who args, if null left then atFunctions (\_ _ -> owners) r else LFn Unknown owners left r)
  where
    left = drop (length args) ps
    owners = resultHolds (LFn Unknown held ps r) args

-- a function whose body is not known may call one that it is given, or one
-- inside what it is given, any number of times, and so a closure that it gets from it
calledFreely :: String -> [LShape] -> [Finding]
calledFreely who args = concat
  [ demandOwnership (holder [f]) (mayCall who (callableAt i)) ++ demandOwnership (LFn Unknown (makes f) [] LU) (mayCall who (madeOf (callableAt i)))
    | (i, a) <- zip [0 ..] args, f <- functionsIn a ]

-- A definition, a constructor, a lambda or a local function: the arguments bind
-- its own variables, and what it asks of those is met or refused.
applyKnown :: LinInfo -> String -> [Demand] -> [LShape] -> [LShape] -> LShape -> [LShape] -> ([Finding], LShape)
applyKnown li who asks held ps r args
  | null left = (found, substBy (\v -> M.findWithDefault (if own v then LU else LVar v) v now) r)
  | otherwise = (found, LFn (Known (rest ++ theirRest)) (nub (held ++ concatMap ownersIn args ++ self)) still (waiting (bound pending) r))
  where
    left = drop (length args) ps
    own v = v `S.notMember` liScope li
    bindings shapes = M.fromListWith (++) [(v, [(way, s)]) | (v, way, s) <- concat (zipWith matchWays ps shapes), own v]
    joined = M.map (foldr1 joinLShape . map snd) . bindings
    bound keep = M.map (substBy (\v -> M.findWithDefault (LVar v) v (given keep))) (joined apart)
    now = bound S.empty
    found = concatMap (met now) asks ++ [x | (ask, _) <- theirAsks, x <- met (given S.empty) ask]
    -- A type variable can stand both for what an argument function takes and for
    -- another argument (`app twice f`): the one is then called with the other. So
    -- what those functions ask of a parameter, they ask of all that reaches it.
    theirAsks = [(ask, reaching (demanded v)) | LFn (Known theirs) _ _ _ <- callees, ask@(Demand v _) <- theirs]
    callees = concatMap functionsIn spelled
    spelled = functions freely apart
    functions f = zipWith (\i -> eachFunction (\path -> f (concatMap (('.' :) . show) (i : path)))) [0 :: Int ..]
    -- one function can be there twice, and is then called with different things
    apart | S.null shared = args
          | otherwise = functions (\place -> renameVars (\v -> if v `S.member` shared then v ++ '%' : place else v)) args
    shared = case concatMap functionsIn args of
      fs@(_ : _ : _) -> S.fromList [w | (v, _ : _ : _) <- M.toList (M.fromListWith (++) [(v, [()]) | f <- fs, v <- varsIn f, v /= heldVar, own v]), w <- [v, madeOf v]]
      _ -> S.empty
    -- the variables of those functions' parameters, and what reaches each: owners
    -- in the arguments, and (where `keep` has it) one that is still to be given
    params = S.fromList [v | LFn _ _ qs _ <- callees, v <- parameterVars qs, own v]
    param o = case o of LVar v -> v `S.member` params; _ -> False
    given keep = M.fromSet (\v -> let from = S.toList (reaching v) in holder (filter (not . param) (concatMap arrives from) ++ [LVar w | w <- from, w `S.member` keep])) params
    arrives v = M.findWithDefault [] v direct
    direct = M.fromListWith (++)
      [(v, ownersIn t) | not (S.null params), ss <- M.elems (bindings spelled), (Takes, taker) <- ss, (Gives, s) <- ss, (v, t) <- flows taker s, param (LVar v)]
    reaching = go S.empty . (: [])
      where
        go seen [] = seen
        go seen (v : vs)
          | v `S.member` seen = go seen vs
          | otherwise = go (S.insert v seen) ([w | o@(LVar w) <- arrives v, param o] ++ vs)
    -- one whose body is not known may call what it is given any number of times
    freely place f = case f of
      LFn Unknown holds qs t ->
        let qs' = callables ("given" ++ place) qs
         in LFn (Known ([Demand v (mayCall ("a function given to " ++ who) v) | v <- parameterVars qs'] ++ [Demand (heldOf w) "" | LVar w <- makes f])) holds qs' (resultOf (LFn Unknown holds qs' t))
      _ -> f
    -- Too few arguments: what is left of the function holds the owners among
    -- them, and one of its own if the body makes one before it takes the rest.
    -- Its variables get a name of their own, apart from any in those owners.
    -- What it asks of the parameters that are left, and what the functions it was
    -- given ask of them, is asked when it is given those.
    self = concat [[LL | v == heldVar] ++ concat [ownersIn (M.findWithDefault LU w (bound pending)) | Just w <- [heldOfVar v]] | Demand v _ <- asks]
    later v = if own v then v ++ "'" else v
    waiting known = substBy (\v -> M.findWithDefault (LVar (later v)) v known)
    still = map (waiting (joined spelled)) left
    pending = S.fromList (parameterVars still) `S.intersection` params
    rest = concat [ case M.lookup (fromMaybe (demanded v) (heldOfVar v)) (bound pending) of
                      Just s -> [Demand (onVariable (const w) v) message | w <- lvars s, w `S.member` pending]
                      Nothing -> [Demand (onVariable later v) message]
                    | Demand v message <- asks ]
    theirRest = [Demand (onVariable (const w) v) message | (Demand v message, from) <- theirAsks, w <- S.toList (S.intersection from pending)]

-- "cannot take a single-use closure there": the parameter that a variable of
-- a callable's is in
mayCall :: String -> Name -> String
mayCall who v
  | isMade v = who ++ " may call what " ++ argument ++ " gives back" ++ often ++ "a function that gives back a single-use closure there (one over a linear value that it made)"
  | otherwise = who ++ " may call " ++ argument ++ often ++ "a single-use closure there (a lambda or partial application that captured a linear value)"
  where
    argument = (if fnVarNested v then "a function inside its argument" else "its function argument") ++ maybe "" (\i -> " #" ++ show (1 + i)) (fnVarPosition (demanded v))
    often = " more than once (or never), so it cannot take "

-- What is wrong with an owner for this variable of a function (or a constant) with
-- these parameters and this result. It can be an argument, or part of one; a value
-- that comes out of one, such as an element of a list, which is what the message then
-- speaks of; one that the function gets itself, as the answer to a request that it
-- sends; and where it is none of these, a function in the result takes it.
duplicates :: String -> [LShape] -> LShape -> Name -> String -> String
duplicates who ps r v ofType
  | null ps = "a function in " ++ who ++ given
  | any (v `isPartOf`) ps = who ++ given
  | v `elem` concatMap varsIn ps = ofItsOwn ++ " that it gets from its argument, so that cannot be an owned value"
  | v `elem` lvars r = ofItsOwn ++ ", so that cannot be an owned value"
  | otherwise = "a function that " ++ who ++ " gives back" ++ given
  where
    given = " duplicates or discards its argument" ++ ofType ++ ", so it cannot take an owned value there"
    ofItsOwn = who ++ " duplicates or discards a value" ++ ofType
    w `isPartOf` p = case p of
      LVar u -> u == w
      LTupS parts -> any (w `isPartOf`) parts
      LRecS fs _ -> any ((w `isPartOf`) . snd) fs
      _ -> False

withGlobals :: LinInfo -> LinInfo
withGlobals li = li {liGlobals = Lazy.fromSet (globalShape li) (M.keysSet (liConSh li) `S.union` M.keysSet (liSigs li))}

-- The shape of a global name: a definition's by its signature and what its body
-- asks, a constructor's by its fields, and that of a function without a body by its
-- signature and what Ownership.Primitives says of it. A constant is one of no
-- parameters, which `apply` turns into its value. The variables are spelled apart
-- from those of the definition that uses it.
globalShape :: LinInfo -> Name -> LShape
globalShape li g
  | Just (value, fields) <- M.lookup g (liConSh li) =
      let ps = callables "" fields
       in shape [Demand v (stored v) | v <- parameterVars ps] ps value
  | Just (ps, r) <- M.lookup g (liSigs li) =
      if hasBody
        then shape [Demand v (message ps r v) | v <- required, v /= heldItself, '@' `notElem` v, maybe True isMade (heldOfVar v)] ps r
        else let (taken, asks) = givenTo g who ps r in shape (asks ++ [Demand v (mayCall who v) | not (callsOnce g), v <- called ps]) taken r
  | otherwise = LU
  where
    hasBody = g `S.member` liDefined li
    required = M.findWithDefault [] g (liUnres li)
    own v = v ++ '@' : g
    -- What a function without a body may call, any number of times: a function that
    -- it is given, and what that one gives back, where this is a function too. That is
    -- so where its type says it, and for a foreign function also where the argument
    -- takes several values, since it may be given the first of them alone. Where it is
    -- a type variable, as in `map : (a -> b) -> ...`, nothing can call it, and what the
    -- variable is asked covers a single-use closure.
    called ps =
      nub [ w | LFn _ held qs t <- concatMap functionsIn ps, LVar v <- held, callable v
              , let answersFunction = not (null (functionsIn t)) || not (isListed g || null (drop 1 qs))
              , w <- v : [madeOf v | answersFunction] ]
    shape asks ps r = LFn (Known [Demand (onVariable own v) m | Demand v m <- asks])
                          [LL | heldItself `elem` required]
                          (map (substBy (LVar . own)) ps)
                          (eachFunction (result ps) (substBy (\v -> if v == heldVar then keeps else LVar (own v)) r))
    -- a function in the result: what the body's own asks there, and what the
    -- functions it gives back can hold. Without a body nothing is known of it.
    result ps path f = case f of
      LFn _ held qs t | hasBody ->
        let taken = concatMap varsIn qs ++ parameterVars qs
            asks = [Demand v' (if callable (demanded v) then mayCall (inside ps) v else message ps LU v) | v <- required, let v' = onVariable own v, demanded v' `elem` taken]
            known = LFn (Known (asks ++ [Demand heldVar "" | (heldVar ++ '@' : resultAt path) `elem` required])) held qs
         in known (atFunctions (\_ _ -> resultHolds (known t) qs) t)
      _ -> f
    -- what the functions in its result hold: an owner that the body made, or
    -- what a call gives for these variables
    keeps = holder ([LL | heldVar `elem` required] ++ [LVar (own v) | Just v <- map heldOfVar required])
    who = "'" ++ sourceName g ++ "'"
    inside ps = if null ps then "a function in " ++ who else "a function that " ++ who ++ " gives back"
    message ps r v
      | callable (demanded v) = mayCall who v
      | Just _ <- owesVar v = copies
      | Just w <- copiedVar v = who ++ " copies its argument" ++ ofType w ++ " into a message, so it cannot take an owned value there; move it with sendLinear"
      | otherwise = copies
      where copies = duplicates who ps r (demanded v) (ofType (demanded v))
    -- an inferred signature's variable has a number, which says nothing
    ofType v = if take 1 v == "?" then "" else " of type `" ++ v ++ "`"
    -- the field's type cannot say that what it holds is used once: refused, or
    -- asked of a parameter of the enclosing definition
    stored v
      | isMade v = "constructor " ++ who ++ " cannot store a function that gives back a single-use closure (one over a linear value that it made) in a function-typed field: the field's type cannot say so"
      | otherwise = "constructor " ++ who ++ " cannot store a single-use closure (a lambda or partial application that captured a linear value) in a function-typed field: the field's type cannot say it is single-use; pass the owner as its own field instead"

-- a closure or partial application that holds an owner is itself
-- single-use; say so, since nothing in its type is linear
closureNote :: LShape -> String
closureNote s = case s of
  LFn {} | isLin s -> "; it is a closure or partial application holding a linear value, so it is single-use"
  _ -> ""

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
pathShape _ sh = partOf sh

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
checkArm li env sshape (p, body)
  | isCoveredArm body = linSExpr li env body -- its value went to an earlier arm
  | otherwise =
      let binds = bindPat li p sshape
          env' = M.union (M.fromList binds) env
          (es, c, s) = linSExpr li env' body
          errs = maybe [] (usedOnce (\v k -> "linear variable '" ++ v ++ "' bound in pattern used " ++ show k ++ " time(s), expected 1") binds) c
          c' = fmap (\cc -> foldr M.delete cc (map fst binds)) c
       in (wildLinErrs li p sshape ++ es ++ errs, c', s)

linBlock :: LinInfo -> M.Map Name LShape -> [SStmt] -> SExpr -> LRes
linBlock li env [] final = linSExpr li env final
linBlock li env (SBind n ps rhs : rest) final
  -- the clauses after a guard: checked once, and used where a path calls them
  | isFallthrough n =
      let (e1, c1, s1) = linSExpr li (M.union (M.fromList [(p, LU) | p <- ps]) env) rhs
          (e2, c2, s2) = linBlock li {liFallthrough = M.insert n (c1, s1) (liFallthrough li)} env rest final
       in (e1 ++ e2, c2, s2)
  -- the scrutinee of a `case` with guards: each guard that fails asks for it again
  | guardedCase `isPrefixOf` n =
      let (e1, c1, sh) = linSExpr li env rhs
          (e2, c2, s2) = linBlock li (M.insert n LU env) rest final
          again = demandOwnership sh "a `case` with `when` cannot take a linear value, because an arm whose condition fails hands it on to the next arm -- take it apart in a `case` without `when`, then test"
       in (e1 ++ again ++ e2, plusCnt c1 c2, s2)
  | otherwise =
      let (e1, c1, sh)
            | bindsFunction ps rhs = localFunction li env n ps rhs
            | otherwise = linSExpr li env rhs
          (e2, c2, s2) = linBlock li (M.insert n sh env) rest final
          errs = maybe [] (usedOnce (\v k -> "linear variable '" ++ v ++ "' used " ++ show k ++ " time(s), expected exactly 1" ++ closureNote sh) [(n, sh)]) c2
       in (e1 ++ e2 ++ errs, plusCnt c1 (fmap (M.delete n) c2), s2)
linBlock li env (SBindPat p rhs : rest) final =
  let (e1, c1, sh) = linSExpr li env rhs
      e1w = e1 ++ wildLinErrs li p sh
      binds = bindPat li p sh
      env' = M.union (M.fromList binds) env
      (e2, c2, shf) = linBlock li env' rest final
      errs = maybe [] (usedOnce (\v k -> usedTimes ("linear variable '" ++ v ++ "'") k) binds) c2
      c2' = fmap (\cc -> foldr M.delete cc (map fst binds)) c2
   in (e1w ++ e2 ++ errs, plusCnt c1 c2', shf)
linBlock li env (SUnit rhs : rest) final =
  let (e1, c1, sh) = linSExpr li env rhs
      e1d = demandOwnership sh ("statement discards a linear value" ++ consumeIt)
      (e2, c2, shf) = linBlock li env rest final
   in (e1 ++ e1d ++ e2, plusCnt c1 c2, shf)

-- `n ps = rhs` or `n = fn ... -> ...` in a block. Its own name is in scope in
-- it, so it can call itself: what it asks of its parameters is then found by
-- checking it until a round asks for nothing more. Only the second form may
-- hold an owner, since that makes it a function of one call.
localFunction :: LinInfo -> M.Map Name LShape -> Name -> [Name] -> SExpr -> LRes
localFunction li env n ps rhs
  | recursive = settle (bottom li rhs)
  | otherwise = once env'
  where
    recursive = n `notElem` ps && n `elem` sFree rhs
    captured = [(v, s) | not (null ps) || recursive, v <- sFree rhs, v /= n, v `notElem` ps, Just s <- [M.lookup v env], isLin s]
    captures = concat [demandOwnership s ("local function '" ++ localName n ++ "' captures linear variable(s) " ++ show (map fst captured)) | (_, s) <- captured]
    env' = foldr (\(v, _) -> M.insert v LU) env captured
    once around = let (found, count, shape) = lambda li around rhs in (captures ++ found, count, shape)
    lambda at around e = case e of
      _ | not (null ps) -> linFunction at around (Just n) ps e
      SMark offset inner -> marked at offset (\here -> lambda here around inner)
      SLam qs body -> linFunction at around (Just n) qs body
      _ -> linSExpr at around e
    settle shape =
      let result@(_, _, next) = once (M.insert n (inItself shape) env')
          grown = joinLShape shape next
       in if grown == shape then result else settle grown
    bottom at e = case e of
      _ | not (null ps) -> plain at ps e
      SMark offset inner -> bottom at {liAt = (fst (liAt at), Just (SourceOffset offset))} inner
      SLam qs body -> plain at qs body
      _ -> LU
    plain at qs body = let (shapes, given) = functionType at qs body in LFn (Known []) [] shapes (fromMaybe LU given)
    -- Inside itself its type variables are the ones around, but every call gives
    -- its parameters new functions to hold.
    inItself shape = case shape of
      LFn (Known asks) held qs r ->
        let own = S.fromList (filter callable (concatMap varsIn qs))
            other v = if v `S.member` own && v `S.notMember` liScope li then v ++ "'" else v
            rename = substBy (LVar . other)
         in LFn (Known [Demand (onVariable other v) message | Demand v message <- asks]) held (map rename qs) (rename r)
      _ -> shape
