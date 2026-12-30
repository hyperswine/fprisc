{-# LANGUAGE LambdaCase #-}

-- Precond: type-level preconditions ("contracts") for FPRISC.
--
-- A signature part may name and constrain a parameter:
--
--     addAmount : (n : Int | n > 0) -> State -> State.
--
-- The predicate is NOT a type-system feature: it is a runtime check at
-- the call boundary, in the crash/supervision tier -- EXCEPT where the
-- compiler can discharge it statically from local facts, in which case
-- no code is emitted at all.  Facts come from exactly the places a
-- proposition becomes locally true:
--
--   * the function's OWN preconditions (obligations propagate: a
--     precondition on my signature is a fact inside my body)
--   * clause guards        f x | x > 0 = ...
--   * case discrimination  case n != 0 of True -> ... (and int-literal
--     arms: matching 0 / falling through past 0)
--   * literal block binds  k = 3; ...
--
-- The predicate grammar is deliberately the smallest decidable
-- fragment: comparisons (== != < <= > >=) over integer arithmetic
-- (+ - *) of variables and literals, combined with and2/or2.  Anything
-- outside the fragment is a compile error on the SIGNATURE, never a
-- silent fallback -- the line between "provable" and "runtime-checked"
-- must be stable, not solver-mood-dependent.
--
-- An undischarged obligation compiles to a call-site check with blame:
--
--     precondition violated: addAmount requires (n > 0), got n=-3 (in update)
--
-- crashing the actor via the ordinary `error` prim (the BEAM tier).
-- The builtin division axiom (`/` requires divisor != 0) is analyzed
-- and reported identically, but an undischarged divisor falls back on
-- the runtime's existing division-by-zero trap instead of a wrapper:
-- `/` is operator-dispatched by operand TYPE after this pass runs, so
-- an inserted Int comparison could mistype a non-Int division site.
--
-- That is the rule in Base and above. The Builtin profile has no run-time
-- tier (v1.0 semantics §7 rule 3): there an undischarged obligation is
-- refused (`refusals`), so no precondition trap is reachable and none has to
-- be counted in a bound. A division is refused once inference has said that
-- it divides integers (`openDivision`): a float's never traps.
-- Escaping function values use typed checked entries instead: aliases,
-- fields and higher-order calls cannot discard the contract. Direct named
-- partial applications check supplied arguments immediately and retain an
-- entry for the rest. Escaped function values check their full boundary
-- when saturated; their PAP arguments are still evaluated/captured once.

module Precond
  ( PreTable,
    PreInts (..),
    PreStatus (..),
    PreNote (..),
    preNote,
    preTable,
    preInts,
    assumeAtoms,
    refinedTable,
    refinedIntFields,
    refinedRange,
    codecPredicate,
    refinedCtors,
    expandRefined,
    refinedErrors,
    reservedEntry,
    splitMeasure,
    logicalPred,
    validatePre,
    validatePreUses,
    renderNote,
    Tier (..),
    refusals,
    unproved,
    openDivision,
    divisionRefusal,
    renderP,
    conjuncts,
    entails,
    applyPreconds,
    entryNeeded,
    partialEntriesUsed,
    dropUnusedPartialEntries,
    checkedName,
    plainName,
    shownName,
  )
where

import Control.Monad (forM, unless, when)
import Control.Monad.State.Strict
import Data.List (foldl', isPrefixOf, isSuffixOf, stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import Frontend.Syntax
import Frontend.Traverse (bindingScope, bindsFunction, patVars, stripPosTops, transformE, unmark)
import Data.Char (isUpper)
import Core.Primitives (primArities)

--------------------------------------------------------------------------------
-- the precondition table (from TSig) + fragment validation
--------------------------------------------------------------------------------

type PreTable = M.Map Name [Maybe (Name, SExpr)]

preTable :: [STop] -> PreTable
preTable tops =
  M.fromList
    [ (n, pres')
      | TSig n (tys, _) pres <- tops,
        -- reserved entries ($unsafe, $work, $alloc) are not value predicates
        let dom i = if i < length tys then domOf (tys !! i) else DOther
            pres' = [ p >>= \(v, q) -> (,) v . lowerLits (dom i) . lowerLen tys i v . logicalPred <$> snd (splitMeasure q)
                    | (i, p) <- zip [0 :: Int ..] (filter (not . reservedEntry) pres) ],
        any (/= Nothing) (map (fmap (const ())) pres')
    ]

-- The numeric domain of each parameter of each signature. `Int` is exact,
-- so offset reasoning over its arithmetic is sound. `I32` and `I64` wrap:
-- their arithmetic is evaluated only while every step stays in range, and
-- their predicate literals are constants of the width (`I32.truncN 0`).
data NumDom = DInt | DWidth Name Integer Integer | DOther deriving (Eq, Show)

-- Whole-program facts the pass needs beside the precondition table, built
-- from every unit so a bind gets the same answer in the merged program and
-- in its own unit: each signature's parameter domains, and the functions
-- that compute a length (read by the prover as `len x`).
data PreInts = PreInts
  { piDoms :: M.Map Name [NumDom],
    piLens :: M.Map Name Name,
    -- Leave what the pass knows as assumptions for the code generator. Off
    -- by default, so Sol and the checks that read the rewritten program see
    -- none. Where a predicate is known to hold -- at the entry of a function
    -- for its own preconditions (every caller proved or checked them: a
    -- direct call is settled at its site, and a function value enters
    -- through its `$precond` entry), and in place of a proved `require` --
    -- an assumption states it: no code, read by the range pass
    -- (docs/2026-12-01-ASSUME-FACTS.md).
    piAssume :: Bool,
    -- Mark each division whose divisor is not proved nonzero, for inference
    -- to say what it divides (`openDivision`). Off by default, like piAssume.
    piMark :: Bool,
    -- Top-level names defined as a constant (`constants`).
    piConsts :: M.Map Name SExpr,
    -- Postconditions (Int amendment A5): a function whose result type is a
    -- refined alias ensures its predicate, over `$result`, in the result's
    -- numeric domain. Checked at each return, a fact at each call site.
    piPosts :: M.Map Name (NumDom, SExpr),
    -- A name as a failure at run time says it. A program can read that text, so it is
    -- the same on every host: a module's function by its own name. Sol knows it by the
    -- importer's alias as well, and says which that is.
    piShown :: Name -> String,
    -- How many arguments each definition takes before its body runs. With
    -- none it runs where it is named; given fewer it is a partial
    -- application, which runs nothing (`runsNothing`).
    piArity :: M.Map Name Int
  }

-- a predicate or a value with its names as a failure says them
named :: PreInts -> SExpr -> SExpr
named ints = transformE (\sh e -> case e of SVar n | S.notMember n sh -> SVar (piShown ints n); _ -> e) S.empty

preInts :: [STop] -> PreInts
preInts tops = PreInts (M.fromList [(n, map domOf tys) | TSig n (tys, _) _ <- tops]) (lengthFunctions tops) False False (constants tops)
  (M.fromList [(n, (domOf r, q)) | TSig n (_, r) pres <- tops, Just (k, q) <- pres, k == ensuresKey]) shownName
  (M.fromListWith max [(f, length ps + lambdas (unmark e)) | TBind f ps _ e <- tops])
  where
    -- `f = fn x -> ...` takes its argument like `f x = ...`
    lambdas e = case e of SLam ps b | not (null ps) -> length ps + lambdas (unmark b); _ -> 0

noInts :: PreInts
noInts = PreInts M.empty M.empty False False M.empty M.empty shownName M.empty

-- the reserved signature entry that carries a postcondition, and the name
-- its predicate gives the result ('$' cannot occur in a source identifier)
ensuresKey, resultVar :: Name
ensuresKey = "$ensures"
resultVar = "$result"

-- An assumption is `case p of True -> body | _ -> error <text>` whose text
-- is two adjacent literal segments: the parser merges adjacent text, so no
-- source program contains this form, and the desugarers read it as a dead
-- arm (Core.Syntax.assumptionText). Only an atom the generated code can
-- state without a call is assumed: comparisons of variables, literals,
-- String lengths and their sums and differences. A List's length
-- (`listLen xs` walks the list) stays with the prover.
assumeAtoms :: Bool -> Name -> S.Set Name -> S.Set Name -> [Atom] -> SExpr -> SExpr
assumeAtoms on caller shadowed hidden atoms body
  | S.member "error" shadowed || not on = body
  | otherwise = foldr wrap body [at | at@(l, op, r) <- atoms, op `elem` cmpOps, side l, side r, not (constA l && constA r)]
  where
    wrap (l, op, r) inner =
      SCase (SBin op l r)
        [ (PCon "True" [], inner),
          (PWild, SApp (SVar "error") (SStrI [SegStr "", SegStr (renderP (SBin op l r) ++ " (in " ++ shownName caller ++ ")")]))
        ]
    side = \case
      SVar v -> argIndex v == Nothing && not (S.member v hidden) && not ("$" `isPrefixOf` v)
      SInt _ -> True
      e | Just _ <- truncConst e -> True
      -- a String's byte length is one load from its header
      SApp (SVar "String.len") x@(SVar _) -> not (S.member "String.len" shadowed) && side x
      SBin op a b | op `elem` ["+", "-"] -> side a && side b
      _ -> False
    constA = \case
      SVar _ -> False
      SBin _ a b -> constA a && constA b
      _ -> True

-- Functions that compute a length, recognised from their definitions, each
-- mapped to the primitive it equals (listLen or String.len): a one-parameter
-- function whose body is that primitive (or another such function) applied
-- to the parameter, directly or as a lambda (the prelude's `List.len`,
-- std/string's `length`), and one whose body counts a list from 0 with
-- the accumulator loop std/list's `length` uses, or with Sol's fold. Only
-- proofs read this; the code calls the function as written.
lengthFunctions :: [STop] -> M.Map Name Name
lengthFunctions tops0 = grow M.empty
  where
    tops = stripPosTops tops0
    once = M.filter (== (1 :: Int)) (M.fromListWith (+) [(f, 1) | TBind f _ _ _ <- tops])
    single f = M.member f once
    unary =
      [(f, x, b) | TBind f [PVar x] [] b <- tops, single f]
        ++ [(f, x, b) | TBind f [] [] (SLam [x] b) <- tops, single f]
    counters = S.fromList [g | TBind g [PVar xs, PVar n] [] b <- tops, single g, counts g xs n b]
    counts g xs n = \case
      SCase (SVar s) [a1, a2] | s == xs -> arms [a1, a2] || arms [a2, a1]
      _ -> False
      where
        arms [(PCon "Nil" [], SVar m), (PCon "Cons" [_, PVar r], step)] = m == n && stepOf r step
        arms _ = False
        stepOf r = \case
          SApp (SApp (SVar h) (SVar r')) (SBin "+" a b) -> h == g && r' == r && plusOne a b
          _ -> False
        plusOne a b = case (a, b) of (SVar m, SInt 1) -> m == n; (SInt 1, SVar m) -> m == n; _ -> False
    direct m x = \case
      SApp (SVar k) (SVar y) | y == x, k `elem` lenFns -> Just k
      SApp (SVar k) (SVar y) | y == x, Just b <- M.lookup k m -> Just b
      SApp (SApp (SVar g) (SVar y)) (SInt 0) | y == x, S.member g counters -> Just "listLen"
      SApp (SApp (SApp (SVar "foldl") (SLam [n, e] (SBin "+" (SVar n') (SInt 1)))) (SInt 0)) (SVar y)
        | y == x, n' == n, e /= n, solFold -> Just "listLen"
      _ -> Nothing
    -- Sol's `foldl` is a primitive, and its `List.len` counts with it; a
    -- `foldl` that is defined here may be anything
    solFold = null [() | TBind "foldl" _ _ _ <- tops]
    grow m =
      let m' = M.union m (M.fromList [(f, b) | (f, x, body) <- unary, Just b <- [direct m x body]])
       in if M.size m' == M.size m then m else grow m'

-- Top-level names whose value is a constant the compiler can read, so that
-- `n / limit` and `n < limit` are settled as they are with the number written
-- out. A literal is always an Int and Int arithmetic is exact, so the value is
-- the program's own; a fixed-width constant is read only as `truncConst` does.
constants :: [STop] -> M.Map Name SExpr
constants tops0 = grow M.empty
  where
    tops = stripPosTops tops0
    defined = M.fromListWith (+) [(f, 1 :: Int) | TBind f _ _ _ <- tops]
    candidates = [(c, e) | TBind c [] [] e <- tops, M.lookup c defined == Just 1]
    -- each round reads the names the last one settled, so order is no matter
    -- and a name defined through itself is never settled
    grow m =
      let m' = M.union m (M.fromList [(c, k) | (c, e) <- candidates, M.notMember c m, Just k <- [constant m e]])
       in if M.size m' == M.size m then m else grow m'
    constant m e
      | Just _ <- truncConst e = Just e
      | otherwise = SInt <$> value m e
    value m = \case
      SInt n -> Just n
      SVar c | Just (SInt n) <- M.lookup c m -> Just n
      SUnary "-" a -> negate <$> value m a
      SBin "+" a b -> (+) <$> value m a <*> value m b
      SBin "-" a b -> (-) <$> value m a <*> value m b
      SBin "*" a b -> (*) <$> value m a <*> value m b
      -- (a count past 65536 is left unread: the number alone would fill the
      -- compiler's memory, and an unread constant only leaves a proof undone)
      SApp (SApp (SVar "BITSHIFTL") a) b | M.notMember "BITSHIFTL" defined -> do
        x <- value m a
        k <- value m b
        if k >= 0 && k <= 65536 then Just (x * 2 ^ k) else Nothing
      _ -> Nothing

-- read a recognised length function as the primitive it equals, and a
-- constant's name as its value (unless a local binding shadows the name), for
-- facts and goals only
canonLen :: PreInts -> S.Set Name -> SExpr -> SExpr
canonLen ints sh = go
  where
    go = \case
      SVar c | not (S.member c sh), Just k <- M.lookup c (piConsts ints) -> k
      SApp (SVar f) a | not (S.member f sh), Just b <- M.lookup f (piLens ints) -> SApp (SVar b) (go (unmark a))
      -- the prelude's `not`, which a local of that name is not
      SApp (SVar "not") a | not (S.member "not" sh) -> SUnary "not" (go a)
      SApp f a -> SApp (go f) (go a)
      SBin op a b -> SBin op (go a) (go b)
      SMark _ e -> go e
      e -> e

domOf :: Ty -> NumDom
domOf = \case
  TCon "Int" [] -> DInt
  TCon w [] | Just (lo, hi) <- lookup w widths -> DWidth w lo hi
  _ -> DOther

-- the fixed-width integer types with arithmetic, and their signed ranges
widths :: [(Name, (Integer, Integer))]
widths = [("I32", (-(2 ^ (31 :: Int)), 2 ^ (31 :: Int) - 1)), ("I64", (-(2 ^ (63 :: Int)), 2 ^ (63 :: Int) - 1))]

-- `I32.truncN k` with k in range is the constant k (literals are Int, so a
-- fixed-width constant is written this way in code and in predicates)
truncConst :: SExpr -> Maybe Integer
truncConst = \case
  SApp (SVar f) (SInt k)
    | (w, ".truncN") <- break (== '.') f,
      Just (lo, hi) <- lookup w widths,
      k >= lo && k <= hi -> Just k
  _ -> Nothing

-- the evaluation range for arithmetic in a domain: Nothing is exact; an
-- unknown domain uses I32's, which no integer type with arithmetic exceeds
-- without wrapping
rangeOf :: NumDom -> Maybe (Integer, Integer)
rangeOf = \case
  DInt -> Nothing
  DWidth _ lo hi -> Just (lo, hi)
  DOther -> lookup "I32" widths

-- A literal in a predicate on an I32 or I64 parameter is that width's
-- constant, so the run-time check type-checks.
lowerLits :: NumDom -> SExpr -> SExpr
lowerLits dom = case dom of
  DWidth w _ _ -> go w
  _ -> id
  where
    go w = \case
      SInt k -> SApp (SVar (w ++ ".truncN")) (SInt k)
      -- a length is an Int: marked so validation refuses the mixed predicate
      SApp (SVar f) a | f `elem` ("len" : lenFns) -> SApp (SVar ("$len:" ++ w)) a
      SBin op a b -> SBin op (go w a) (go w b)
      SApp (SApp (SVar c) a) b | c `elem` ["and2", "or2"] -> SApp (SApp (SVar c) (go w a)) (go w b)
      e -> e

-- `len x` in a predicate is the length atom. It lowers by the declared type
-- of the parameter it names, to the function code already calls, so the
-- run-time check is ordinary code and a guard spelled `listLen xs` states
-- the same fact. A Vector is linear (reading its length hands it back), so
-- it is not an atom yet; any other type keeps `len` and validation refuses.
lowerLen :: [Ty] -> Int -> Name -> SExpr -> SExpr
lowerLen tys own ownName = go
  where
    go = \case
      SApp (SVar "len") (SVar x) | Just f <- lenFor x -> SApp (SVar f) (SVar x)
      SBin op a b -> SBin op (go a) (go b)
      SApp f a -> SApp (go f) (go a)
      e -> e
    lenFor x = do
      j <- if x == ownName then Just own else argIndex x
      t <- if j < length tys then Just (tys !! j) else Nothing
      case t of
        TCon "List" [_] -> Just "listLen"
        TCon "String" [] -> Just "String.len"
        _ -> Nothing

--------------------------------------------------------------------------------
-- refined aliases: `Pos = Refine (n : Int | n > 0).`
--------------------------------------------------------------------------------

-- A refined alias is a parameter type that carries a precondition. Wherever
-- it is a parameter's type, the parameter takes the base type and the
-- predicate (conjoined with the parameter's own, if any), so the rest of
-- the pipeline sees an ordinary contract. As a function's result type it is
-- a postcondition (Int amendment A5): the result takes the base type and the
-- signature carries the predicate over `$result` (ensuresKey), checked at
-- each return by applyPreconds. Elsewhere (a field, a type argument) nothing
-- would check it, so it is refused.
type RefTable = M.Map Name (Name, Ty, SExpr)

-- Wire decoding checks the same logical predicate as a parameter contract.
codecPredicate :: Name -> Ty -> SExpr -> SExpr
codecPredicate v t = lowerLits (domOf t) . lowerLen [t] 0 v . logicalPred

refinedTable :: [STop] -> RefTable
refinedTable tops = M.fromList [(n, (v, t, p)) | TRefine n v t p <- tops]

-- A constructor with a refined field (Int amendment A4) is a boundary: the
-- field takes the base type and the predicate, and every construction goes
-- through a generated function `$new:C`, a signature with the field
-- predicates as parameter contracts and a body that applies C. The three
-- outcomes, the checked entries for a constructor used as a value, and the
-- blame all come from the call machinery; a pattern that binds the field
-- takes the predicate as a fact (patCtorFacts). Patterns keep naming C.
type CtorTable = M.Map Name (Name, [Name], [Ty])

refinedCtors :: RefTable -> [STop] -> CtorTable
refinedCtors tab tops =
  M.fromList [(c, (n, ps, ts)) | TType n _ ps cons <- tops, (c, ts) <- cons, any refd ts]
  where refd = \case TCon a [] -> M.member a tab; _ -> False

-- | The fields of each constructor declared with a refined Int that its
-- predicate keeps between two constants inside `small`, the range of a tagged
-- word, with those constants. Such a field can hold the integer itself
-- (Compiler.DataLayout). A part of the predicate this does not read only leaves
-- the range wider. Read it from the declarations before `expandRefined`.
refinedIntFields :: (Integer, Integer) -> [STop] -> M.Map Name [(Int, (Integer, Integer))]
refinedIntFields small tops =
  M.filter (not . null) (M.map fields (refinedCtors (refinedTable tops) tops))
  where
    fields (_, _, ts) = [(i, range) | (i, TCon a []) <- zip [0 ..] ts, Just range <- [M.lookup a ranges]]
    ranges =
      M.fromList
        [ (n, (lo, hi))
          | TRefine n v (TCon "Int" []) p <- tops,
            let atoms = [at | at@(l, _, r) <- conjuncts (logicalPred p), S.null (S.delete v (varsA l `S.union` varsA r))],
            let known = bounds M.empty (intFact v : atoms) v,
            Just lo <- [bLo known],
            Just hi <- [bHi known],
            lo <= hi, fst small <= lo, hi <= snd small
        ]

-- | The constants a refined type's predicate keeps its value between, or its
-- length when the base is a List or a String. As in `refinedIntFields`, a part
-- of the predicate this does not read only leaves the range wider, so a reader
-- who needs the whole rule needs the predicate too (Frontend.Paths `typeWire`).
refinedRange :: Name -> Ty -> SExpr -> (Maybe Integer, Maybe Integer)
refinedRange v base p = (atLeast (bLo known), bHi known)
  where
    measured = case base of TCon "Int" [] -> False; _ -> True
    atoms = [at | at@(l, _, r) <- conjuncts (size (logicalPred (unmark p))), S.null (S.delete v (varsA l `S.union` varsA r))]
    known = bounds M.empty (intFact v : [(SVar v, ">=", SInt 0) | measured] ++ atoms) v
    -- a length is never negative: not worth saying
    atLeast lo = if measured && lo == Just 0 then Nothing else lo
    size e = case e of
      SApp (SVar "len") a | measured, SVar x <- unmark a, x == v -> SVar v
      SBin op a b -> SBin op (size (unmark a)) (size (unmark b))
      SMark _ a -> size a
      _ -> e

newCtor :: Name -> Name
newCtor c = "$new:" ++ c

-- a generated name shown as the source name
plainName :: Name -> Name
plainName n = if "$new:" `isPrefixOf` n then drop 5 n else n

-- a name as a message says it: a module's function carries the module's hash
-- (`share@0b80...`), which tells a reader nothing
shownName :: Name -> String
shownName = takeWhile (/= '@') . plainName

expandRefined :: RefTable -> CtorTable -> [STop] -> [STop]
expandRefined tab ctors
  | M.null tab = id
  | otherwise = concatMap top
  where
    top = \case
      TRefine {} -> []
      TSig n (tys, r) pres ->
        let (params, markers) = splitAt (length tys) pres
            params' = params ++ replicate (length tys - length params) Nothing
            ensures = case r of
              TCon a [] | Just (v, _, q) <- M.lookup a tab -> [Just (ensuresKey, substV v (SVar resultVar) q)]
              _ -> []
         in [TSig n (map base tys, base r) (zipWith expand tys params' ++ markers ++ ensures)]
      TType n lin ps cons ->
        TType n lin ps [(c, map base ts) | (c, ts) <- cons]
          : concat
            [ [ TSig (newCtor c) (map base ts, TCon n (map TVarT ps)) (map (`expand` Nothing) ts),
                TBind (newCtor c) (map PVar args) [] (foldl' SApp (SVar c) (map SVar args))
              ]
              | (c, ts) <- cons,
                M.member c ctors,
                let args = ["$f" ++ show i | i <- [0 .. length ts - 1]]
            ]
      TBind n ps gs b -> [TBind n ps (map (mapGuardE viaNew) gs) (viaNew b)]
      TEval b -> [TEval (viaNew b)]
      TStruct n sigs fs -> [TStruct n sigs [(f, viaNew b) | (f, b) <- fs]]
      t -> [t]
    -- a construction is the generated function; constructors are never shadowed
    viaNew
      | M.null ctors = id
      | otherwise = transformE (\_ e -> case e of SVar c | M.member c ctors -> SVar (newCtor c); _ -> e) mempty
    base t = case t of
      TCon a [] | Just (_, b, _) <- M.lookup a tab -> b
      _ -> t
    expand t mp = case t of
      TCon a [] | Just (v, _, q) <- M.lookup a tab -> Just $ case mp of
        Nothing -> (v, q)
        Just (u, p) -> (u, SBin "and" (substV v (SVar u) q) p)
      _ -> mp

refinedErrors :: RefTable -> [STop] -> [String]
refinedErrors tab tops
  | M.null tab = []
  | otherwise =
      [ "the refined type " ++ a ++ " is used " ++ place ++ ": a refined type can only be a parameter's, a result's or a constructor field's type (nothing checks it there)"
        | (place, ty) <- placed,
          a <- uses ty
      ]
        ++ [ "the refined type " ++ a ++ " is used in field " ++ f ++ " of the record " ++ n
               ++ ": a record field cannot be refined in 1.0 (a record is structural, so nothing marks which records carry the predicate); "
               ++ "use a constructor field instead, e.g. `" ++ n ++ " = Type (" ++ unwords (n : map (tyArg . snd) fs) ++ ")`, which is checked where it is built"
             | TShape n fs <- tops,
               (f, ty) <- fs,
               a <- uses ty
           ]
  where
    placed = concat
      [ case t of
          TSig n (tys, r) _ ->
            [("inside a parameter type of " ++ n, ty) | TCon c args <- tys, M.member c tab, ty <- args]
              ++ [("inside a parameter type of " ++ n, ty) | ty <- tys, not (topRefined ty)]
              ++ [("inside the result type of " ++ n, r) | not (topRefined r)]
          TType n _ _ cons -> [("in a constructor of " ++ n, ty) | (_, ts) <- cons, ty <- ts, not (topRefined ty)]
          TRefine n _ ty _ -> [("as the base of " ++ n, ty)]
          _ -> []
        | t <- tops
      ]
    topRefined = \case TCon c [] -> M.member c tab; _ -> False
    -- a field type as one constructor argument, for the suggestion
    tyArg = \case
      TCon c [] -> c
      TCon c args -> "(" ++ unwords (c : map tyArg args) ++ ")"
      TVarT v -> v
      _ -> "_"
    uses = \case
      TCon c args -> [c | M.member c tab] ++ concatMap uses args
      TVApp _ args -> concatMap uses args
      TTup ts -> concatMap uses ts
      TArrT x y -> uses x ++ uses y
      TRecT fs _ -> concatMap (uses . snd) fs
      _ -> []

-- A pattern that binds a refined constructor field names the predicate as a
-- fact about the bound variable: `case checkPos n of IsPos p -> ...` knows
-- `p > 0`. Looks through tuples and nested constructor patterns.
patCtorFacts :: PreTable -> PreInts -> SPat -> [Atom]
patCtorFacts tab ints = go
  where
    go = \case
      PCon c ps
        | Just pres <- M.lookup (newCtor c) tab ->
            let doms = M.findWithDefault [] (newCtor c) (piDoms ints) ++ repeat DOther
             in concat
                  [ [intFact v | d == DInt] ++ conjuncts (substV pn (SVar v) q)
                    | (PVar v, Just (pn, q), d) <- zip3 ps (pres ++ repeat Nothing) doms
                  ]
                  ++ concatMap go ps
        | otherwise -> concatMap go ps
      PTup ps -> concatMap go ps
      _ -> []

-- `$argJ.name`: a reference to the earlier parameter J (Frontend.Parser).
argIndex :: Name -> Maybe Int
argIndex n = case n of
  '$' : 'a' : 'r' : 'g' : rest | (ds@(_ : _), '.' : _) <- span (`elem` ['0' .. '9']) rest -> Just (read ds)
  _ -> Nothing

argName :: Name -> Name
argName n = case argIndex n of
  Just _ -> drop 1 (dropWhile (/= '.') n)
  Nothing -> n

-- the length functions the solver reads as the length atom
lenFns :: [Name]
lenFns = ["listLen", "String.len"]

-- Every function that the solver reads as "the length of": a signature may use those
-- of `lenFns`, a test in a body also a vector's. `$indexLength` is this pass's own, for
-- a length known from a literal, whatever the type.
lengthAtoms :: [Name]
lengthAtoms = "$indexLength" : "Vector.len" : lenFns

-- and2/or2 are predicate grammar, not calls to a caller's (possibly
-- shadowed) helper. Lower them to the unshadowable Boolean syntax before
-- checks or own facts are generated. Source guards keep ordinary call
-- semantics and cannot acquire facts merely from a helper's spelling.
logicalPred :: SExpr -> SExpr
logicalPred = \case
  SApp (SApp (SVar "and2") a) b -> SBin "and" (logicalPred a) (logicalPred b)
  SApp (SApp (SVar "or2") a) b -> SBin "or" (logicalPred a) (logicalPred b)
  SBin op a b -> SBin op (logicalPred a) (logicalPred b)
  e -> e

-- the signature list also carries the $unsafe marker and the $work/$alloc
-- resource bounds (FPRISC.fullSig): never a value predicate
reservedEntry :: Maybe (Name, SExpr) -> Bool
reservedEntry = maybe False ((== "$") . take 1 . fst)

-- `(x : T | x >= 0 and measure x)`: one predicate slot, two readers.  The
-- `measure` conjunct is a termination declaration for Safety.measureCheck;
-- whatever remains is the value precondition this pass discharges or
-- guards.  Returns (the measure's expression, the remaining predicate).
splitMeasure :: SExpr -> (Maybe SExpr, Maybe SExpr)
splitMeasure e = case e of
  SApp (SVar "measure") m -> (Just m, Nothing)
  SBin "and" a b -> comb a b (SBin "and")
  SApp (SApp (SVar "and2") a) b -> comb a b (\x y -> SApp (SApp (SVar "and2") x) y)
  _ -> (Nothing, Just e)
  where
    comb a b mk =
      let (ma, ra) = splitMeasure a
          (mb, rb) = splitMeasure b
       in ( case ma of Just _ -> ma; Nothing -> mb,
            case (ra, rb) of
              (Just x, Just y) -> Just (mk x y)
              (Just x, Nothing) -> Just x
              (Nothing, y) -> y
          )

-- the decidable fragment: cmp atoms over +,-,* of vars/ints, and2/or2
validatePre :: PreTable -> [String]
validatePre tab =
  [ "precondition on " ++ f ++ " (" ++ v ++ "): outside the decidable fragment: " ++ renderP p
    | (f, pres) <- M.toList tab,
      Just (v, p) <- pres,
      not (okPred p)
  ]
  ++
  [ "precondition on " ++ f ++ " (" ++ v ++ "): len needs a List or String parameter: "
      ++ renderP p ++ " (a Vector length is not a precondition atom yet: reading it moves the vector)"
    | (f, pres) <- M.toList tab,
      Just (v, p) <- pres,
      okPred p,
      hasLen v p
  ]
  ++
  [ "precondition on " ++ f ++ " (" ++ v ++ "): the literal " ++ show k ++ " does not fit " ++ w
      ++ " (" ++ show lo ++ " .. " ++ show hi ++ ")"
    | (f, pres) <- M.toList tab,
      Just (v, p) <- pres,
      SApp (SVar t) (SInt k) <- subterms p,
      (w, ".truncN") <- [break (== '.') t],
      Just (lo, hi) <- [lookup w widths],
      k < lo || k > hi
  ]
  ++
  [ "precondition on " ++ f ++ " (" ++ v ++ "): len is an Int, so it cannot be compared with "
      ++ w ++ " values: " ++ renderP p
    | (f, pres) <- M.toList tab,
      Just (v, p) <- pres,
      w : _ <- [[drop 5 t | SApp (SVar t) _ <- subterms p, "$len:" `isPrefixOf` t]]
  ]
  ++
  [ "precondition on " ++ f ++ " (" ++ v ++ "): free predicate names are not supported: "
      ++ unwords (S.toList free) ++ "; only its own parameter " ++ v
      ++ " and the signature's other named parameters are in scope"
    | (f, pres) <- M.toList tab,
      (i, Just (v, p)) <- zip [0 :: Int ..] pres,
      okPred p,
      let free = S.filter (not . other i) (predVars p `S.difference` S.singleton v),
      not (S.null free)
  ]
  where
    okPred e = case e of
      SApp (SApp (SVar c) a) b | c `elem` ["and2", "or2"] -> okPred a && okPred b
      SBin op a b | op `elem` ["and", "or"] -> okPred a && okPred b
      SBin op a b | op `elem` cmpOps -> okA a && okA b
      _ -> False
    okA = \case
      SVar _ -> True
      SInt _ -> True
      SApp (SVar f) (SInt _) | f `elem` [w ++ ".truncN" | (w, _) <- widths] -> True
      SApp (SVar f) (SVar _) | "$len:" `isPrefixOf` f -> True
      SApp (SVar f) (SVar _) | f `elem` ("len" : lenFns) -> True
      SBin op a b | op `elem` ["+", "-", "*"] -> okA a && okA b
      SUnary "-" a -> okA a
      _ -> False
    -- a `len` left unlowered over a parameter: its type has no length atom
    -- (a free name gets the free-name error below instead)
    hasLen v = \case
      SApp (SVar "len") (SVar x) -> x == v || maybe False (const True) (argIndex x)
      SApp a b -> hasLen v a || hasLen v b
      SBin _ a b -> hasLen v a || hasLen v b
      _ -> False
    other i n = maybe False (/= i) (argIndex n)
    subterms e = e : case e of
      SBin _ a b -> subterms a ++ subterms b
      SApp a b -> subterms a ++ subterms b
      _ -> []

    -- Do not capture a global by spelling its name into a caller's scope:
    -- the predicate may name only its own parameter and earlier ones (by
    -- position, `$argJ.x`), which the pass substitutes with arguments. A
    -- separate measure expression was already removed by splitMeasure.
    predVars = \case
      SApp (SApp (SVar c) a) b | c `elem` ["and2", "or2"] -> predVars a `S.union` predVars b
      SApp (SVar f) a | f `elem` ("len" : lenFns) -> predVars a
      SBin _ a b -> predVars a `S.union` predVars b
      SVar n -> S.singleton n
      _ -> S.empty

cmpOps :: [Name]
cmpOps = ["==", "!=", "<", "<=", ">", ">="]

--------------------------------------------------------------------------------
-- notes (the compile-time obligation report)
--------------------------------------------------------------------------------

-- Refuted: the facts prove the predicate FALSE at this site, so reaching it
-- always fails; v1.0 semantics §7 rule 2 refuses it in every layer.
-- Unproved: a builtin's precondition (builtinPres) that the facts do not
-- prove.  A builtin precondition has no run-time tier (no check, no
-- masking), so an unproved one is refused like a false one.
data PreStatus
  = Discharged | RuntimeCheck | BuiltinTrap | Refuted | Unproved
  -- An index not proved in range: the operation tests it, in every profile,
  -- and stops with the words of a failed precondition. It is listed as the
  -- open preconditions are, but Builtin does not refuse it yet: 85 functions
  -- of the prelude and the std modules that Builtin compiles hold one
  -- (docs/2026-12-25-INDEXING-DECISION.md; tests/sol-checks/open-indexes.sol
  -- holds the count, which may only fall).
  | IndexTrap
  deriving (Eq)

data PreNote = PreNote
  { pnCaller :: Name,
    pnCallee :: Name,
    pnPred :: String,
    pnStatus :: PreStatus,
    -- For a refuted call: the parameter the predicate is about and the
    -- argument as written, kept apart from the predicate so that the refusal
    -- can say each in its own words.
    pnGiven :: Maybe (Name, String),
    -- The nearest source mark around the site (a statement, a branch, a case
    -- arm or a clause body), from which the drivers find the line and column.
    pnAt :: Maybe Int
  }

preNote :: Name -> Name -> String -> PreStatus -> PreNote
preNote caller callee p st = PreNote caller callee p st Nothing Nothing

renderNote :: PreNote -> String
renderNote (PreNote caller callee p0 st given _) =
  if callee == "require"
    then "precond: " ++ shownName caller ++ ": require (" ++ p ++ "): " ++ s
    else if callee == "ensures"
    then "precond: " ++ shownName caller ++ " ensures (" ++ p ++ "): " ++ s
    else "precond: " ++ shownName caller ++ " -> " ++ shownName callee ++ " requires (" ++ p ++ "): " ++ s
  where
    p = p0 ++ maybe "" ((", given " ++) . snd) given
    s = case st of
      Discharged -> "discharged statically"
      RuntimeCheck -> "runtime check inserted"
      BuiltinTrap -> "runtime trap (builtin)"
      Refuted -> "always false here (refused)"
      Unproved -> "not proved here (refused: a builtin precondition is compile-time only)"
      IndexTrap -> "runtime check inserted (index)"

-- What an obligation the facts do not prove becomes (v1.0 semantics §7):
-- one reported check or trap at run time in Base and above (rule 4), a
-- refusal in Builtin, whose programs are compiled without either (rule 3).
data Tier = ChecksAtRunTime | ProvedOnly deriving (Eq)

-- What is refused: a precondition proved FALSE where it is reached (v1.0
-- semantics §7 rule 2; `1 / 0` does not compile), and with ProvedOnly each
-- one that is not proved.  Such a site carries no run-time check, so every
-- consumer of applyPreconds must report these.  `/` and `%` are left to
-- `divisionRefusal`: their operand type is not known yet.  Each begins
-- "in NAME:", which the drivers turn into the definition's file and line,
-- and then "@OFFSET~ " when the site's source mark is known
-- (Diagnostic.Render.legacyDiagnostic), which they turn into the column.
--
-- A refuted call names the callee first, in backticks: the renderer looks for
-- that name from the mark on, so the caret lands on the call. It says the
-- predicate and the argument apart ("requires `n < 10` ... passes `12` for
-- `n`"); they used to be one bracket, "(n < 10, given 12)". It suggests no
-- repair, because none is certain: the argument, a guard and the
-- precondition may each be the thing that is wrong (audit of 29 December
-- 2026, item 12).
refusals :: Tier -> [PreNote] -> [String]
refusals tier notes =
  [ "in " ++ pnCaller n ++ ": " ++ site n ++ if pnCallee n == "require"
      then "require (" ++ pnPred n ++ ") is false here"
      else if pnCallee n == "ensures"
      then "the result type ensures (" ++ pnPred n ++ "), which is false at this return"
      else "`" ++ shownName (pnCallee n) ++ "` requires `" ++ pnPred n ++ "`, which is false here"
        ++ case pnGiven n of
          -- an argument written as the parameter's own name adds nothing
          Just (param, arg) | arg /= param -> ": this call passes `" ++ arg ++ "` for `" ++ param ++ "`."
          _ -> "."
    | n <- notes, pnStatus n == Refuted
  ]
  ++
  [ "in " ++ pnCaller n ++ ": " ++ shownName (pnCallee n) ++ " requires (" ++ pnPred n ++ "), which is not proved here"
      ++ " (a builtin's precondition is checked at compile time only: guard the call, or state it as a precondition of " ++ shownName (pnCaller n) ++ ")"
    | n <- notes, pnStatus n == Unproved
  ]
  ++
  [ unproved noRunTimeTier n
    | tier == ProvedOnly,
      n <- notes, pnStatus n == RuntimeCheck || pnStatus n == BuiltinTrap && pnCallee n `notElem` ["(/)", "(%)"]
  ]

site :: PreNote -> String
site n = maybe "" (\o -> "@" ++ show o ++ "~ ") (pnAt n)

-- the refusal of one obligation nothing proved, and why it needs a proof
unproved :: String -> PreNote -> String
unproved because n = "in " ++ pnCaller n ++ ": " ++ case pnCallee n of
  "require" -> "require (" ++ pnPred n ++ ") is not proved here" ++ instead "guard it"
  "ensures" -> "the result type ensures (" ++ pnPred n ++ "), which is not proved at this return" ++ instead "guard the return"
  f -> shownName f ++ " requires (" ++ pnPred n ++ "), which is not proved here"
    ++ instead (if f `elem` ["(/)", "(%)"] then "guard the divisor" else "guard the call")
  where instead guardIt = " (" ++ because ++ ": " ++ guardIt ++ ", or state it as a precondition of " ++ shownName (pnCaller n) ++ ")"

noRunTimeTier :: String
noRunTimeTier = "profile builtin has no run-time check"

-- The mark on a division whose divisor is not proved nonzero. Inference takes
-- it off and records which operator the site turned out to be
-- (Infer.Result.inferenceDivisions). '?' cannot begin a source identifier.
openDivision :: Name
openDivision = "?divides"

-- the same refusal for a division inference found to be an integer's
divisionRefusal :: Name -> Name -> String
divisionRefusal caller op = unproved noRunTimeTier (preNote caller ("(" ++ op ++ ")") "divisor != 0" BuiltinTrap)

-- Builtin preconditions: (what an unproved call gets, index of the
-- constrained argument, its name and numeric domain, the predicate over it).
-- Proved at compile time from the same facts as a user precondition.
-- A fixed-width shift has no run-time tier in any layer: an unproved site is
-- refused (Unproved), and it may only be called with that argument supplied,
-- since as a value or a partial application short of it nothing could prove
-- it.  The others trap at run time (BuiltinTrap), as `/` and `%` do.
builtinPres :: M.Map Name (PreStatus, Int, Name, NumDom, SExpr)
builtinPres = M.fromList $
  [ (w ++ "." ++ op, (Unproved, 1, "k", DInt, inRange "k" n))
    | (w, n) <- widths, op <- ["shl", "shrU", "shr"] ]
  ++ [ (w ++ "." ++ op, (BuiltinTrap, 1, "i", DInt, inRange "i" n))
       | (w, n) <- widths, op <- ["setBit", "clearBit", "testBit"] ]
  ++ [ (w ++ "." ++ op, (BuiltinTrap, 1, "b", DWidth w (negate (2 ^ (n - 1))) (2 ^ (n - 1) - 1), SBin "!=" (SVar "b") (SInt 0)))
       | (w, n) <- widths, op <- ["quot", "rem", "mod", "divU", "remU"] ]
  -- the prelude's own, which `%` means on Int, and `/` as a field of Int
  ++ [ ("Int." ++ op, (BuiltinTrap, 1, "b", DInt, SBin "!=" (SVar "b") (SInt 0))) | op <- ["mod", "/"] ]
  ++ [ (op, (BuiltinTrap, 1, "k", DInt, SBin ">=" (SVar "k") (SInt 0))) | op <- ["BITSHIFTL", "BITSHIFTR", "BITSET", "BITCLEAR", "BITTEST"] ]
  where
    widths = [("I32", 32), ("I64", 64 :: Integer)]
    inRange v n = SBin "and" (SBin ">=" (SVar v) (SInt 0)) (SBin "<" (SVar v) (SInt n))

renderP :: SExpr -> String
renderP = \case
  SVar n -> argName n
  SInt n -> show n
  SApp (SVar f) (SInt n) | ".truncN" `isSuffixOf` f -> show n
  SBin op a b -> renderP a ++ " " ++ op ++ " " ++ renderP b
  SUnary op a -> op ++ renderP a
  SApp (SApp (SVar c) a) b
    | c `elem` ["and2", "or2"] ->
        "(" ++ renderP a ++ ") " ++ take (length c - 1) c ++ " (" ++ renderP b ++ ")"
  SApp (SVar f) a | f `elem` ("len" : lengthAtoms) || "$len:" `isPrefixOf` f -> "len " ++ renderP a
  _ -> "<pred>"

--------------------------------------------------------------------------------
-- facts and entailment
--------------------------------------------------------------------------------

-- a fact/pred atom: lhs `op` rhs over the arithmetic fragment
type Atom = (SExpr, Name, SExpr)

-- flatten a (guard) expression into conjunct atoms; only shapes we
-- understand contribute -- anything else contributes NO facts (sound:
-- fewer facts only means fewer discharges)
conjuncts :: SExpr -> [Atom]
conjuncts e = case e of
  SBin "and" a b -> conjuncts a ++ conjuncts b
  SBin op a b | op `elem` cmpOps -> [(a, op, b)]
  SUnary "not" a -> negAtom a
  SVar "False" -> [never]
  _ -> []

-- what holds where e is false; of `a or b`, that neither does
negAtom :: SExpr -> [Atom]
negAtom e = case e of
  SBin "or" a b -> negAtom a ++ negAtom b
  SBin op a b
    | Just op' <- lookup op opposite -> [(a, if op `elem` ["==", "!="] || whole a || whole b then op' else failed op, b)]
  SUnary "not" a -> conjuncts a
  SVar "True" -> [never]
  _ -> []

-- holds nowhere: the arm `False` of a constant `True`
never :: Atom
never = (SInt 0, "==", SInt 1)

opposite :: [(Name, Name)]
opposite = [("==", "!="), ("!=", "=="), ("<", ">="), (">=", "<"), (">", "<="), ("<=", ">")]

-- What a failed `a < b` says of numbers in a line is `a >= b`. A float may be
-- NaN, which is neither below a number nor at least it, and this pass reads a
-- program whose types are not worked out yet. So a failed comparison is kept as
-- one until something shows that its sides are whole numbers (`settled`); every
-- other reader passes over it.
failed :: Name -> Name
failed op = "not " ++ op

-- an integer literal or a length stands in it, so it is a whole number
whole :: SExpr -> Bool
whole = \case
  SInt _ -> True
  SBin _ a b -> whole a || whole b
  SUnary _ a -> whole a
  SApp (SVar f) (SVar _) | f `elem` lengthAtoms -> True
  e -> maybe False (const True) (truncConst e)

-- The variables known to hold whole numbers: declared Int, or compared with an
-- integer literal, a length or another such variable (the two sides of a
-- comparison have one type). `goal` counts too when its own type is an integer.
wholeVars :: NumDom -> [Atom] -> S.Set Name
wholeVars exact atoms = grow (S.unions [vs | (vs, True) <- sides])
  where
    sides = [(numbers l `S.union` numbers r, exact /= DOther && i == (0 :: Int) || op == "int" || whole l || whole r) | (i, (l, op, r)) <- zip [0 ..] atoms]
    grow known
      | S.size more == S.size known = known
      | otherwise = grow more
      where more = S.unions (known : [vs | (vs, _) <- sides, not (S.disjoint vs known)])
    numbers = \case
      SVar v -> S.singleton v
      SBin _ a b -> numbers a `S.union` numbers b
      SUnary _ a -> numbers a
      _ -> S.empty

-- the facts as a goal about whole numbers may use them
settled :: S.Set Name -> [Atom] -> [Atom]
settled numbers facts = [at | f <- facts, Just at <- [read' f]]
  where
    read' at@(l, op, r) = case lookup op [(failed o, o') | (o, o') <- opposite] of
      Nothing -> Just at
      Just op' | whole l || whole r || not (S.disjoint (varsA l `S.union` varsA r) numbers) -> Just (l, op', r)
               | otherwise -> Nothing

flipOp :: Name -> Name
flipOp op = case op of "<" -> ">"; ">" -> "<"; "<=" -> ">="; ">=" -> "<="; o -> o

-- structural equality on the arithmetic fragment
eqA :: SExpr -> SExpr -> Bool
eqA (SVar a) (SVar b) = a == b
eqA (SInt a) (SInt b) = a == b
eqA (SBin o a b) (SBin o' a' b') = o == o' && eqA a a' && eqA b b'
eqA (SUnary o a) (SUnary o' a') = o == o' && eqA a a'
eqA (SApp (SVar f) a) (SApp (SVar f') a') = f == f' && eqA a a'
eqA _ _ = False

-- variables mentioned by an atom/expr (fragment only)
varsA :: SExpr -> S.Set Name
varsA = \case
  SVar n -> S.singleton n
  SBin _ a b -> varsA a `S.union` varsA b
  SUnary _ a -> varsA a
  SApp (SVar f) a -> S.insert f (varsA a)
  _ -> S.empty

atomVars :: Atom -> S.Set Name
atomVars (a, _, b) = varsA a `S.union` varsA b

-- equality environment: x == k facts (either orientation)
constEnv :: [Atom] -> M.Map Name Integer
constEnv facts =
  M.fromList $
    [(v, k) | (SVar v, "==", c) <- facts, Just k <- [constOf c]]
      ++ [(v, k) | (c, "==", SVar v) <- facts, Just k <- [constOf c]]

constOf :: SExpr -> Maybe Integer
constOf = \case
  SInt k -> Just k
  e -> truncConst e

evalA :: M.Map Name Integer -> SExpr -> Maybe Integer
evalA = evalR Nothing

-- Evaluate arithmetic; with a range, give up as soon as a step leaves it,
-- because the machine value wrapped and differs from the integer one.
evalR :: Maybe (Integer, Integer) -> M.Map Name Integer -> SExpr -> Maybe Integer
evalR rng env = go
  where
    go = \case
      SInt n -> Just n
      SVar v -> M.lookup v env
      SBin "+" a b -> step ((+) <$> go a <*> go b)
      SBin "-" a b -> step ((-) <$> go a <*> go b)
      SBin "*" a b -> step ((*) <$> go a <*> go b)
      SUnary "-" a -> step (negate <$> go a)
      e -> truncConst e
    step r = case (rng, r) of
      (Just (lo, hi), Just k) | k < lo || k > hi -> Nothing
      _ -> r

-- per-var bounds gathered from facts: (lower, upper, not-equal set)
data Bounds = Bounds {bLo :: Maybe Integer, bHi :: Maybe Integer, bNe :: S.Set Integer}

bounds :: M.Map Name Integer -> [Atom] -> Name -> Bounds
bounds env facts x = foldl' step (Bounds Nothing Nothing S.empty) facts
  where
    step b at@(l, op, r)
      | SVar v <- l, v == x, Just k <- ev at r = apply b op k
      | SVar v <- r, v == x, Just k <- ev at l = apply b (flipOp op) k
      | otherwise = b
    -- a fact computed in a wrapping type is read only while it stayed in
    -- range (I32's, the narrowest integer type with arithmetic)
    ev at = evalR (if exactAtom facts at then Nothing else rangeOf DOther) env
    apply b op k = case op of
      "==" -> b {bLo = maxLo (bLo b) k, bHi = minHi (bHi b) k}
      "!=" -> b {bNe = S.insert k (bNe b)}
      ">" -> b {bLo = maxLo (bLo b) (k + 1)}
      ">=" -> b {bLo = maxLo (bLo b) k}
      "<" -> b {bHi = minHi (bHi b) (k - 1)}
      "<=" -> b {bHi = minHi (bHi b) k}
      _ -> b
    maxLo Nothing k = Just k
    maxLo (Just j) k = Just (max j k)
    minHi Nothing k = Just k
    minHi (Just j) k = Just (min j k)

-- does the fact set entail the predicate?  (conservative: False just
-- means "insert the runtime check")
-- the facts prove p false: p's negation is entailed
refutes :: [Atom] -> SExpr -> Bool
refutes = refutesI DOther

-- as refutes; the Bool says the predicate's arithmetic is known to be Int
refutesI :: NumDom -> [Atom] -> SExpr -> Bool
refutesI exact facts p = maybe False (entailsI exact facts) (negP p)
  where
    negP = \case
      SApp (SApp (SVar "and2") a) b -> SBin "or" <$> negP a <*> negP b
      SApp (SApp (SVar "or2") a) b -> SBin "and" <$> negP a <*> negP b
      SBin "and" a b -> SBin "or" <$> negP a <*> negP b
      SBin "or" a b -> SBin "and" <$> negP a <*> negP b
      SBin op a b | Just op' <- lookup op opposite -> Just (SBin op' a b)
      _ -> Nothing

-- The facts cannot all hold, so nothing runs here and nothing is owed: with
-- `chunk = 0`, `if chunk > 0 then n / chunk else n` divides nothing by 0.
-- A local that holds a literal has a known length: with `v` of 4 elements,
-- `if i < Vector.len v then Vector.get i v` misses nothing at `i = 4` either.
impossible :: [Atom] -> Bool
impossible known = contradictory facts || or [refutes facts (SBin op l r) | (l, op, r) <- facts, op `elem` cmpOps]
  where
    facts = settled (wholeVars DOther known) known

entails :: [Atom] -> SExpr -> Bool
entails = entailsI DOther

-- The domain is that of the parameter the predicate constrains. In Int,
-- arithmetic is exact and offset reasoning applies; otherwise arithmetic is
-- evaluated in the domain's range and offset reasoning applies only to
-- atoms that are exact on their own.
entailsI :: NumDom -> [Atom] -> SExpr -> Bool
entailsI exact known p = case p of
  SApp (SApp (SVar "and2") a) b -> entailsI exact known a && entailsI exact known b
  SApp (SApp (SVar "or2") a) b -> entailsI exact known a || entailsI exact known b
  SBin "and" a b -> entailsI exact known a && entailsI exact known b
  SBin "or" a b -> entailsI exact known a || entailsI exact known b
  SBin op a b | op `elem` cmpOps -> atomEnt (a, op, b) || linear (a, op, b)
  _ -> False
  where
    numbers = wholeVars exact ([(a, op, b) | SBin op a b <- [p]] ++ known)
    facts = settled numbers known
    env = constEnv facts
    atomEnt at@(l, op, r)
      -- 1. fully evaluable under the equality env
      | Just kl <- ev l, Just kr <- ev r = cmpInt op kl kr
      -- 2. var-vs-const: decide against gathered interval/ne bounds
      | SVar v <- l, Just k <- ev r = varCmp v op k
      | SVar v <- r, Just k <- ev l = varCmp v (flipOp op) k
      -- 3. syntactic match against a fact (modulo orientation)
      | otherwise = any (matches at) facts
    cmpInt op x y = case op of
      "==" -> x == y; "!=" -> x /= y
      "<" -> x < y; "<=" -> x <= y
      ">" -> x > y; ">=" -> x >= y
      _ -> False
    varCmp v op k =
      let Bounds lo hi ne = bounds env facts v
       in case op of
            "!=" -> S.member k ne || maybe False (> k) lo || maybe False (< k) hi
            ">" -> maybe False (> k) lo
            ">=" -> maybe False (>= k) lo
            "<" -> maybe False (< k) hi
            "<=" -> maybe False (<= k) hi
            "==" -> lo == Just k && hi == Just k
            _ -> False
    -- 4. offset reasoning over exact atoms (difference constraints)
    ev = evalR (rangeOf exact) env
    linear at = (exact == DInt || exactAtom facts at) && notItself at && diffEntails [f | f <- facts, exactAtom facts f] at
    -- `x <= x`, unless x is NaN
    notItself (SVar v, _, SVar w) = v /= w || S.member v numbers
    notItself _ = True
    matches (l, op, r) (l', op', r') =
      (op == op' && eqA l l' && eqA r r')
        || (flipOp op == op' && eqA l r' && eqA r l')
        || (op `elem` ["==", "!="] && op == op' && eqA l r' && eqA r l')

--------------------------------------------------------------------------------
-- offset reasoning: difference constraints over exact atoms
--------------------------------------------------------------------------------

-- `x - y <= c`, `x <= c` and `x >= c` facts over variables and length atoms,
-- closed by shortest paths. Integer difference constraints are decidable
-- and closed under this closure, so the provable line stays predictable:
-- `i >= 0` proves `i + 1 >= 0`, and `i < len xs` proves `i + 1 <= len xs`.
-- A fact with two same-signed terms or a coefficient other than 1 is not a
-- difference constraint and contributes nothing; a goal of that shape is
-- decided from the bounds of its terms.

-- Records that a variable is known to be Int (an own parameter declared
-- Int). Read only by exactAtom; every other reader ignores the operator.
intFact :: Name -> Atom
intFact v = (SVar v, "int", SVar v)

-- An atom's arithmetic is exact (no fixed-width wrap) when it has none on
-- variables, when it mentions a length (so both sides are Int), or when
-- every variable in it is known Int.
exactAtom :: [Atom] -> Atom -> Bool
exactAtom facts (l, op, r) =
  op `elem` cmpOps && (plain l && plain r || hasLenA l || hasLenA r || all known (S.toList (plainVars l `S.union` plainVars r)))
  where
    plain = \case
      SVar _ -> True
      SInt _ -> True
      e | Just _ <- truncConst e -> True
      SApp (SVar f) (SVar _) -> f `elem` lengthAtoms
      _ -> False
    known v = any (\case (SVar u, "int", _) -> u == v; _ -> False) facts
    plainVars = \case
      SVar v -> S.singleton v
      SBin _ a b -> plainVars a `S.union` plainVars b
      _ -> S.empty

hasLenA :: SExpr -> Bool
hasLenA = \case
  SApp (SVar f) (SVar _) -> f `elem` lengthAtoms
  SBin _ a b -> hasLenA a || hasLenA b
  _ -> False

data Term = TV Name | TL Name deriving (Eq, Ord)

-- a linear form: coefficients per term plus a constant
type Lin = (M.Map Term Integer, Integer)

linOf :: SExpr -> Maybe Lin
linOf = \case
  SInt k -> Just (M.empty, k)
  e | Just k <- truncConst e -> Just (M.empty, k)
  SVar v -> Just (M.singleton (TV v) 1, 0)
  SApp (SVar f) (SVar x) | f `elem` lengthAtoms -> Just (M.singleton (TL x) 1, 0)
  SBin "+" a b -> plus <$> linOf a <*> linOf b
  SBin "-" a b -> plus <$> linOf a <*> (scale (-1) <$> linOf b)
  SUnary "-" a -> scale (-1) <$> linOf a
  SBin "*" a b -> do
    la@(ma, ka) <- linOf a
    lb@(mb, kb) <- linOf b
    if M.null ma then Just (scale ka lb) else if M.null mb then Just (scale kb la) else Nothing
  _ -> Nothing
  where
    plus (m1, k1) (m2, k2) = (M.filter (/= 0) (M.unionWith (+) m1 m2), k1 + k2)
    scale c (m, k) = (M.filter (/= 0) (M.map (* c) m), c * k)

-- `sum <= c` constraints an atom states (`!=` states none)
consOf :: Atom -> [Lin]
consOf (l, op, r) = case (linOf l, linOf r) of
  (Just (ml, kl), Just (mr, kr)) ->
    let m = M.filter (/= 0) (M.unionWith (+) ml (M.map negate mr))
        k = kl - kr
        le = (m, negate k) -- m.t + k <= 0
        ge = (M.map negate m, k) -- m.t + k >= 0
     in case op of
          "<=" -> [le]
          "<" -> [fmap (subtract 1) le]
          ">=" -> [ge]
          ">" -> [fmap (subtract 1) ge]
          "==" -> [le, ge]
          _ -> []
  _ -> []

-- a constraint as an edge u -> v of weight c, meaning v - u <= c
-- (Nothing is the zero node)
type Edge = (Maybe Term, Maybe Term, Integer)

edgeOf :: Lin -> Maybe Edge
edgeOf (m, c) = case M.toList m of
  [] -> Just (Nothing, Nothing, c)
  [(x, 1)] -> Just (Nothing, Just x, c)
  [(x, -1)] -> Just (Just x, Nothing, c)
  [(x, 1), (y, -1)] -> Just (Just y, Just x, c)
  [(y, -1), (x, 1)] -> Just (Just y, Just x, c)
  _ -> Nothing

diffEntails :: [Atom] -> Atom -> Bool
diffEntails facts goal@(gl, gop, gr)
  | gop == "!=" = proves (gl, "<", gr) || proves (gl, ">", gr)
  | otherwise = proves goal
  where
    factEdges = edgesOf facts
    proves at =
      let goals = consOf at
       in not (null goals) && all (\g -> maybe (within g) closedBy (edgeOf g)) goals
    -- `a + b <= c` or `2 * a <= c` is no difference constraint, but the sum
    -- is at most what its terms are at most
    within (m, c) =
      let (nodes, d) = distances (map Just (M.keys m)) factEdges
          most (t, k) = (abs k *) <$> (if k > 0 then d Nothing (Just t) else d (Just t) Nothing)
       in consistent nodes d && maybe False ((<= c) . sum) (mapM most (M.toList m))
    closedBy (u, v, c) =
      let (nodes, d) = distances [u, v] factEdges
       in consistent nodes d && maybe False (<= c) (d u v)

-- Exact facts that cannot all hold, such as a length above 5 that is 3: the
-- differences they state add up to less than nothing around some cycle.
contradictory :: [Atom] -> Bool
contradictory facts = not (consistent nodes d)
  where (nodes, d) = distances [] (edgesOf [f | f <- facts, exactAtom facts f])

-- the least difference known between any two terms of the edges, or of `more`
distances :: [Maybe Term] -> [Edge] -> ([Maybe Term], Maybe Term -> Maybe Term -> Maybe Integer)
distances more edges = (nodes, \a b -> M.lookup (a, b) dist)
  where
    nodes = S.toList (S.fromList (Nothing : more ++ concat [[a, b] | (a, b, _) <- edges]))
    dist = closure nodes (edges ++ neverNegative nodes)

-- no length is
neverNegative :: [Maybe Term] -> [Edge]
neverNegative nodes = [(Just t, Nothing, 0) | Just t@(TL _) <- nodes]

consistent :: [Maybe Term] -> (Maybe Term -> Maybe Term -> Maybe Integer) -> Bool
consistent nodes d = all (\n -> maybe True (>= 0) (d n n)) nodes

edgesOf :: [Atom] -> [Edge]
edgesOf facts = edges0 ++ concat [tighten t c | (l, "!=", r) <- facts, Just (t, c) <- [single l r]]
  where
    edges0 = [e | f <- facts, c <- consOf f, Just e <- [edgeOf c]]
    -- On integers, `x != c` beside a bound `x >= c` (or `x <= c`) tightens
    -- it by one: `i >= 0` and `i != 0` give `i >= 1`.
    single l r = case (consOf (l, "<=", r), consOf (r, "<=", l)) of
      ([(m, c)], _) | [(t, 1)] <- M.toList m -> Just (t, c)
      (_, [(m, c)]) | [(t, 1)] <- M.toList m -> Just (t, c)
      _ -> Nothing
    tighten t c =
      let nodes = S.toList (S.fromList (Nothing : Just t : concat [[a, b] | (a, b, _) <- edges0]))
          dist = closure nodes (edges0 ++ neverNegative nodes)
       in [(Just t, Nothing, negate c - 1) | M.lookup (Just t, Nothing) dist == Just (negate c)]
            ++ [(Nothing, Just t, c - 1) | M.lookup (Nothing, Just t) dist == Just c]

-- all-pairs shortest paths (Floyd-Warshall); a missing pair is unbounded
closure :: [Maybe Term] -> [Edge] -> M.Map (Maybe Term, Maybe Term) Integer
closure nodes edges = foldl' via start nodes
  where
    start =
      M.fromListWith min ([((n, n), 0) | n <- nodes] ++ [((a, b), w) | (a, b, w) <- edges])
    -- Every path through k, from the distances before k was allowed. Only the
    -- pairs that k joins are touched: building the whole table again for each
    -- k made this the dearest thing in a compile once the prelude stated the
    -- bounds of its string loops (a third more allocation for the smallest
    -- program; tests/sol-checks/compile-budget.sol holds it).
    via dist k =
      let known = M.toList dist
          ins = [(i, w) | ((i, k'), w) <- known, k' == k]
          outs = [(j, w) | ((k', j), w) <- known, k' == k]
       in foldl' (\m ((i, dik), (j, dkj)) -> M.insertWith min (i, j) (dik + dkj) m) dist [(a, b) | a <- ins, b <- outs]

--------------------------------------------------------------------------------
-- the pass
--------------------------------------------------------------------------------

data PEnv = PEnv {pFresh :: Int, pNotes :: [PreNote], pHere :: Maybe Int}

type PM = State PEnv

freshV :: PM Name
freshV = do
  s <- get
  put s {pFresh = pFresh s + 1}
  -- '$' cannot occur in a source identifier. A user binding named pcv0
  -- must not capture a generated check (or be captured by its let).
  pure ("$pcv" ++ show (pFresh s))

note :: PreNote -> PM ()
note n = modify (\s -> s {pNotes = n {pnCallee = plainName (pnCallee n), pnAt = pHere s} : pNotes s})

-- transform every TBind; fresh counter resets per bind so a bind
-- rewrites identically whether it is visited in the merged program or
-- in its own unit's list (unit codegen is cached + separate)
applyPreconds :: PreTable -> PreInts -> [STop] -> ([PreNote], [STop])
applyPreconds tab ints tops = (concat notes ++ concat entryNotes, tops' ++ concat entries)
  where
    (tops', notes) = unzip (zipWith top earlierClauses tops)
    -- the clauses of each function seen before each top, in order
    earlierClauses = scanl (\m t -> case t of
      TBind n ps gs _ -> M.insertWith (flip (++)) n [(ps, gs)] m
      _ -> m) M.empty tops
    top prev (TBind n pats g body) =
      let shadow = S.unions (map pvars pats)
          fall = unshadowed shadow (map (canonAtom shadow) (fallthrough (M.findWithDefault [] n prev) pats))
          -- a pattern guard may rebind a parameter's name: an entry
          -- assumption that names it would read the wrong value
          rebound = S.unions [pvars p | GPat p _ <- g]
          entry = assumeAtoms (piAssume ints) n (S.union shadow rebound) rebound (ownPreconds n pats)
          rewrite = do
            (g', sh, facts) <- guards n shadow (map (canonAtom shadow) (ownFacts n pats) ++ fall) g
            body' <- goE tab ints n sh facts (ensureReturns n (S.union shadow rebound) body)
            pure (g', entry body')
          ((g', body'), PEnv _ ns _) = runState rewrite (PEnv 0 [] Nothing)
       in (TBind n pats g' body', reverse ns)
    top _ (TEval body) =
      let (body', PEnv _ ns _) = runState (goE tab ints "<eval>" S.empty [] body) (PEnv 0 [] Nothing)
       in (TEval body', reverse ns)
    top _ (TStruct n sigs fs) =
      let field (f, body) =
            let (body', PEnv _ ns _) = runState (goE tab ints (n ++ "." ++ f) S.empty [] body) (PEnv 0 [] Nothing)
             in ((f, body'), reverse ns)
          (fs', ns) = unzip (map field fs)
       in (TStruct n sigs fs', concat ns)
    top _ t = (t, [])
    -- A postcondition is checked at each return: every tail of the body
    -- binds its value to `$result` and settles the predicate there, with the
    -- facts of its arm, so a return the arm proves costs nothing. A tail call
    -- to the function itself is left alone: its value was checked where that
    -- call returned, and the call stays a tail call.
    ensureReturns n bound body = case M.lookup n (piPosts ints) of
      Nothing -> body
      Just (_, q) -> tails bound body
        where
          tails sh e = case e of
            SMark o x -> SMark o (tails sh x)
            SBlock ss x -> SBlock ss (tails (S.union sh (stmtsBound ss)) x)
            SCase scrut arms -> SCase scrut [(p, tails (S.union sh (pvars p)) b) | (p, b) <- arms]
            _ | selfTail sh e -> e
              | otherwise -> SBlock [SBind resultVar [] e, SUnit (SApp (SVar "$ensure") q)] (SVar resultVar)
          selfTail sh e = case spine (unmark e) of
            (h, _ : _) | SVar f <- unmark h -> f == n && not (S.member n sh)
            _ -> False
          stmtsBound ss = S.unions [case st of SBind x _ _ -> S.singleton x; SBindPat p _ -> pvars p; _ -> S.empty | st <- ss]
    canonAtom sh (l, op, r) = (canonLen ints sh l, op, canonLen ints sh r)
    -- Guards have sequential scope, including pattern-bound names. A
    -- Boolean guard becomes a fact only AFTER its own calls are checked.
    guards _ sh facts [] = pure ([], sh, facts)
    guards n sh facts (g : gs) = do
      (g', sh', facts') <- case g of
        GBool e -> do
          e' <- goE tab ints n sh facts e
          pure (GBool e', sh, facts ++ learned sh (conjuncts (canonLen ints sh e)))
        GPat p e -> do
          e' <- goE tab ints n sh facts e
          let vs = pvars p
          pure (GPat p e', S.union sh vs, dropFacts vs facts ++ unshadowed sh (patCtorFacts tab ints p))
      (gs', sh'', facts'') <- guards n sh' facts' gs
      pure (g' : gs', sh'', facts'')
    -- Keep the original arrow signature on each checked entry. An
    -- anonymous eta lambda loses parameter/return ownership information
    -- in the surface linearity checker, allowing a captured Vector PAP
    -- to be reused. Typed globals retain that existing linear discipline.
    -- Entry k receives all arguments but checks only slots k..arity-1:
    -- slots before k were checked when the partial application was made,
    -- except a slot whose predicate names an argument from k on (deferred).
    localSigs = M.fromList [(n, (ty, ps)) | TSig n ty ps <- tops]
    (entries, entryNotes) = unzip
      [ let args = ["$pcarg" ++ show i | i <- [0 .. length pres - 1]]
            obs = [(i, SVar a, if i < supplied && i `notElem` deferred supplied pres then Nothing else p)
                  | (i, a, p) <- zip3 [0 ..] args pres]
            entry = checkedName n supplied
            (body, PEnv _ ns _) = runState (buildChecked ints n "higher-order call" n obs) (PEnv 0 [] Nothing)
            -- Resource declarations belong to the original body. The
            -- added checks have a real cost, derived normally; never
            -- copy a budget or invent an unsafe escape to hide that cost.
            markers = filter (maybe False ((== "$unsafe") . fst)) sigPres
         in ([TSig entry ty (replicate (length pres) Nothing ++ markers),
              TBind entry (map PVar args) [] body], reverse ns)
      | (n, (ty, sigPres)) <- M.toList localSigs,
        Just pres <- [M.lookup n tab],
        supplied <- [0 .. length pres - 1],
        entryNeeded pres supplied
      ]
    -- A precondition on my own signature is a fact in my body, with its
    -- earlier-parameter references resolved to my pattern names (dropped
    -- when that parameter is not a plain variable). Int parameters are
    -- recorded so offset reasoning knows their arithmetic is exact.
    ownFacts n pats =
      [intFact v | (PVar v, DInt) <- zip pats (M.findWithDefault [] n (piDoms ints))] ++ ownPreconds n pats
        ++ builtinFacts n pats ++ concatMap (patCtorFacts tab ints) pats
    -- The prelude defines `Int.mod` and `Int./` in FP-RISC. Their callers
    -- settle the condition builtinPres gives them, so it is a fact in the
    -- body, as a function's own precondition is.
    builtinFacts n pats = case M.lookup n builtinPres of
      Just (_, i, v, _, p) | PVar w : _ <- drop i pats -> conjuncts (substV v (SVar w) p)
      _ -> []
    ownPreconds n pats =
        case M.lookup n tab of
          Nothing -> []
          Just pres ->
            concat
              [ conjuncts p'
                | (pat, Just (pn, p)) <- zip pats pres,
                  PVar v <- [pat],
                  Just p' <- [resolveRefs (\j -> SVar <$> M.lookup j named) (substV pn (SVar v) p)]
              ]
      where named = M.fromList [(j, v) | (j, PVar v) <- zip [0 :: Int ..] pats]

-- Slots among the first `supplied` whose predicate names an argument at or
-- after `supplied`: a partial application cannot check them yet.
deferred :: Int -> [Maybe (Name, SExpr)] -> [Int]
deferred supplied pres =
  [i | (i, Just (_, p)) <- zip [0 ..] (take supplied pres), any (>= supplied) (refsOf p)]
  where
    refsOf = \case
      SVar n -> maybe [] pure (argIndex n)
      SBin _ a b -> refsOf a ++ refsOf b
      SApp a b -> refsOf a ++ refsOf b
      _ -> []

-- does a call with `supplied` arguments go through the checked entry?
entryNeeded :: [Maybe (Name, SExpr)] -> Int -> Bool
entryNeeded pres supplied = any hasPre (drop supplied pres) || not (null (deferred supplied pres))

-- Reaching a clause means every earlier clause of the function failed.
-- When an earlier clause has only variable patterns and a single Boolean
-- guard, its guard was false: `| a or b` gives `not a` and `not b`, a
-- single comparison gives its negation. Its names are renamed to this
-- clause's pattern names by position (atoms naming a position this clause
-- does not bind to a variable are dropped). Anything else gives nothing.
fallthrough :: [([SPat], [SGuard])] -> [SPat] -> [Atom]
fallthrough earlier pats = concat [failed ps e | (ps, [GBool e]) <- earlier, length ps == length pats, all simple ps]
  where
    simple = \case PVar _ -> True; PWild -> True; _ -> False
    failed ps e =
      let rename = M.fromList [(v, target) | (PVar v, target) <- zip ps (map nameAt pats)]
          nameAt = \case PVar w -> Just w; _ -> Nothing
          bound = M.keysSet rename
          ok at = all (\v -> maybe True (maybe False (const True)) (M.lookup v rename)) (S.toList (atomVars at `S.intersection` bound))
          sub = M.mapMaybe id rename
       in [renameAtom sub at | at <- negOr e, ok at]
    negOr e = case unmark e of
      SBin "or" a b -> negOr a ++ negOr b
      SApp (SApp (SVar "or2") a) b -> negOr a ++ negOr b
      x -> negAtom x
    renameAtom sub (l, op, r) = (renameE sub l, op, renameE sub r)
    renameE sub = \case
      SVar v -> SVar (M.findWithDefault v v sub)
      SBin op a b -> SBin op (renameE sub a) (renameE sub b)
      SApp a b -> SApp (renameE sub a) (renameE sub b)
      SMark _ x -> renameE sub x
      x -> x

-- A function with stated preconditions gets one checked entry for each number
-- of arguments a partial application may hold (`$precond1.f`, `$precond2.f`,
-- ...), beside the one a function value enters through (`$precond0.f`). Only
-- this pass names the entries past the first, where it rewrites a partial
-- application, so one that no rewritten program names has no caller. Each
-- cost the compiler as much as a small function all the way to the code
-- generator: a string loop with bounds on its second and third parameters
-- carried three, which was the whole price of stating the prelude's bounds
-- (docs/2026-12-25-INDEXING-DECISION.md, measured 30 Dec 2026).
-- `$precond0.f` is kept always: operator resolution, structure fields and
-- exports choose it later, by whether it exists.
isPartialEntry :: Name -> Bool
isPartialEntry n = case stripPrefix "$precond" n of
  Just rest -> case span (`elem` ['0' .. '9']) rest of
    (k, '.' : _) -> not (null k) && k /= "0"
    _ -> False
  Nothing -> False

-- the partial-application entries the rewritten program names anywhere
partialEntriesUsed :: [STop] -> S.Set Name
partialEntriesUsed tops = S.filter isPartialEntry (S.unions (map refs tops))
  where
    refs = \case
      TBind _ _ gs e -> names e `S.union` S.unions [names x | g <- gs, x <- case g of GBool q -> [q]; GPat _ q -> [q]]
      TEval e -> names e
      TStruct _ _ fs -> S.unions (map (names . snd) fs)
      _ -> S.empty
    names = \case
      SVar n -> S.singleton n
      SMark _ e -> names e
      SApp f x -> names f `S.union` names x
      SLam _ e -> names e
      SBlock ss e -> names e `S.union` S.unions [names x | s <- ss, x <- case s of SBind _ _ q -> [q]; SBindPat _ q -> [q]; SUnit q -> [q]]
      SCase s arms -> names s `S.union` S.unions (map (names . snd) arms)
      SBin _ a b -> names a `S.union` names b
      SUnary _ a -> names a
      SDelay a -> names a
      SForce a -> names a
      SProj e _ -> names e
      SRec fs -> S.unions (map (names . snd) fs)
      SUpd e fs -> names e `S.union` S.unions (map (names . snd) fs)
      STup es -> S.unions (map names es)
      SList es -> S.unions (map names es)
      SStrI ss -> S.unions [names e | SegExpr e <- ss]
      _ -> S.empty

-- leave out the partial-application entries outside `keep`
dropUnusedPartialEntries :: S.Set Name -> [STop] -> [STop]
dropUnusedPartialEntries keep = filter $ \case
  TBind n _ _ _ -> wanted n
  TSig n _ _ -> wanted n
  _ -> True
  where wanted n = not (isPartialEntry n) || S.member n keep

hasPre :: Maybe a -> Bool
hasPre Nothing = False
hasPre (Just _) = True

checkedName :: Name -> Int -> Name
checkedName n supplied = "$precond" ++ show supplied ++ "." ++ n

-- A signature may describe more arrows than the definition accepts
-- syntactically (the body returns a function). A full-arity checked entry
-- would defer that body's effects until the remaining arrows arrive.
-- Refuse such escaping uses until staged entries can preserve the real
-- application boundaries. Ordinary saturated calls retain their existing
-- checks and are unaffected. Bodyless foreign signatures use their stated
-- arity. The scan reads the same deterministic rewrite codegen consumes.
validatePreUses :: PreTable -> [STop] -> [String]
validatePreUses tab tops =
  [ "require is the precondition builtin (`require cond`); rename this definition"
    | TBind "require" _ _ _ <- tops
  ]
  ++
  [ "precondition on " ++ n ++ ": a contracted function value/partial application requires its definition to accept all "
      ++ show (length pres) ++ " declared parameters (definition accepts " ++ show arity
      ++ "); move returned-function arguments into the definition to preserve application timing"
    | (n, pres) <- M.toList tab,
      Just arity <- [M.lookup n arities], arity /= length pres,
      any (`S.member` used) [checkedName n k | k <- [0 .. length pres - 1]]
  ]
  where
    arities = M.fromList [(n, length ps) | TBind n ps _ _ <- tops]
    transformed = snd (applyPreconds tab noInts tops)
    used = S.unions (map topNames transformed)
    topNames (TBind n _ gs e) | not ("$precond" `isPrefixOf` n) =
      names e `S.union` S.unions [names x | g <- gs, x <- case g of GBool q -> [q]; GPat _ q -> [q]]
    topNames (TEval e) = names e
    topNames (TStruct _ _ fs) = S.unions (map (names . snd) fs)
    topNames _ = S.empty
    names = \case
      SVar n -> S.singleton n
      SMark _ e -> names e
      SApp f x -> names f `S.union` names x
      SLam _ e -> names e
      SBlock ss e -> names e `S.union` S.unions [names x | s <- ss, x <- case s of SBind _ _ q -> [q]; SBindPat _ q -> [q]; SUnit q -> [q]]
      SCase s arms -> names s `S.union` S.unions (map (names . snd) arms)
      SBin _ a b -> names a `S.union` names b
      SUnary _ a -> names a
      SDelay a -> names a
      SForce a -> names a
      SProj e _ -> names e
      SRec fs -> S.unions (map (names . snd) fs)
      SUpd e fs -> names e `S.union` S.unions (map (names . snd) fs)
      STup es -> S.unions (map names es)
      SList es -> S.unions (map names es)
      SStrI ss -> S.unions [names e | SegExpr e <- ss]
      _ -> S.empty

substV :: Name -> SExpr -> SExpr -> SExpr
substV x e = go
  where
    go = \case
      SVar v | v == x -> e
      SVar v -> SVar v
      SInt n -> SInt n
      SBin op a b -> SBin op (go a) (go b)
      SUnary op a -> SUnary op (go a)
      SApp a b -> SApp (go a) (go b)
      other -> other

dropFacts :: S.Set Name -> [Atom] -> [Atom]
dropFacts names = filter (S.null . S.intersection names . atomVars)

pvars :: SPat -> S.Set Name
pvars = S.fromList . patVars

-- application spine, looking through the |> sugar (x |> f a  ==  f a x)
spine :: SExpr -> (SExpr, [SExpr])
spine = go []
  where
    go acc (SApp f a) = go (a : acc) f
    go acc (SBin "|>" x f) = let (h, as) = go [] f in (h, as ++ (x : acc))
    go acc e = (e, acc)

-- An expression whose evaluation runs nothing, so that its place in the
-- order of evaluation cannot be seen: a literal, a lambda, a local name, a
-- definition that takes arguments, and such a definition or a constructor
-- given fewer arguments than it takes, when those run nothing either. A call
-- of a function this unit does not define counts as running. `sh` holds the
-- local names, which shadow the definitions.
runsNothing :: PreInts -> S.Set Name -> SExpr -> Bool
runsNothing ints sh e = case e of
  SMark _ x -> runsNothing ints sh x
  SVar n -> S.member n sh || constructor n || maybe True (> 0) (arity n)
  SInt _ -> True
  SLam _ _ -> True
  SStrI segs -> and [False | SegExpr _ <- segs]
  SProj x _ -> runsNothing ints sh x
  SApp _ _ | (h, as) <- spine e, SVar n <- unmark h, S.notMember n sh, all (runsNothing ints sh) as ->
    constructor n || maybe False (> length as) (arity n)
  _ -> False
  where
    arity n = maybe (lookup n primArities) Just (M.lookup n (piArity ints))
    constructor n = case reverse (takeWhile (/= '.') (reverse n)) of c : _ -> isUpper c; [] -> False

-- Literal strings have already been encoded as bytes by the parser.
-- Length facts live in the normal lexical fact set so rebinding drops them.
indexLength :: [Atom] -> SExpr -> Maybe Integer
indexLength facts e = case unmark e of
  SList xs -> Just (fromIntegral (length xs))
  SVar "Nil" -> Just 0
  SStrI ss -> sum <$> mapM segment ss
  SVar x -> lookup x [(v,n) | (SApp (SVar "$indexLength") (SVar v),"==",SInt n) <- facts]
  _ -> case spine (stripMarks e) of
    (SVar "Vector.fromList",[xs]) -> indexLength facts xs
    _ -> Nothing
  where
    segment (SegStr s) = Just (fromIntegral (length s))
    segment _ = Nothing

goE :: PreTable -> PreInts -> Name -> S.Set Name -> [Atom] -> SExpr -> PM SExpr
goE tab ints caller = go
  where
    go :: S.Set Name -> [Atom] -> SExpr -> PM SExpr
    go sh facts e = case e of
      SVar f | not (S.member f sh), M.member f tab ->
        do checkedValueNotes f (tab M.! f)
           pure (SVar (checkedName f 0))
      -- (the record of the structure `Int` lists `Int.mod`; that is no use of
      -- it, and what reads the field is settled where it does)
      SVar f | not (S.member f sh), not (M.member f tab), Just (open, _, pn, _, p0) <- M.lookup f builtinPres,
               not ((caller ++ ".") `isPrefixOf` f) ->
        do note (preNote caller f (renderP p0 ++ ", for " ++ argName pn ++ " not given at the call") open)
           pure e
      -- (a list has no length to test without walking it, so an open `!` keeps
      -- the run-time's own test; it is listed like the others)
      SBin "!" xs i -> do
        _ <- checkIndex sh facts "(!)" xs i
        SBin "!" <$> go sh facts xs <*> go sh facts i
      -- builtin axiom: the divisor of / must be nonzero.  Analyzed and
      -- reported; the dynamic tier is the runtime's existing trap (no
      -- wrapper: / is TYPE-dispatched after this pass).
      SBin op a b | op `elem` ["/", "%"] -> do
        a' <- go sh facts a
        b' <- go sh facts b
        let divisors = [(known, SBin "!=" c (SInt 0), fragA sh c) | (known, x) <- choices sh facts b', let c = canonLen ints sh x]
            always test = and [decidable && test known p || impossible known | (known, p, decidable) <- divisors]
            shown = case divisors of [(_, p, _)] -> renderP p; _ -> "divisor != 0"
            tell p = note . preNote caller ("(" ++ op ++ ")") p
            division = SBin op a' b'
        if always entails
          then division <$ tell shown Discharged
          else if always refutes
            then division <$ tell "divisor != 0" Refuted
            else (if piMark ints then SApp (SVar openDivision) division else division) <$ tell "divisor != 0" BuiltinTrap
      _ | Just (c, msg) <- requireCall sh e -> fst <$> settleRequire sh facts c msg
      -- the right side of `and` runs only where the left one holds, of `or` only where
      -- it does not
      SBin op a b | op `elem` ["and", "or"] -> do
        a' <- go sh facts a
        let left = canonLen ints sh a'
        SBin op a' <$> go sh (facts ++ learned sh (if op == "and" then conjuncts left else negAtom left)) b
      -- Source order (docs/2026-11-26-V1-SEMANTICS.md §4): `x |> f a`
      -- evaluates `x` before `f` and `a`. The call below is rebuilt as
      -- `f a x`, which runs `a` first, so `x` is bound ahead of it when
      -- both sides still have something to run. Where either side is
      -- already a value no order can be seen and the call stays as it is,
      -- which keeps a pipeline of plain stages in the shape the list
      -- rewrites read.
      SBin "|>" x f
        | not (runsNothing ints sh x), not (runsNothing ints sh f) -> do
            v <- freshV
            go sh facts (SBlock [SBind v [] x] (SBin "|>" (SVar v) f))
      SBin "|>" _ _ -> goSpine sh facts e
      SApp _ _ -> goSpine sh facts e
      -- Remember the mark while its expression is checked, so that a note
      -- made inside knows where in the source it stands.
      SMark o e -> do
        outer <- gets pHere
        modify (\s -> s {pHere = Just o})
        e' <- go sh facts e
        modify (\s -> s {pHere = outer})
        pure (SMark o e')
      SBin op a b -> SBin op <$> go sh facts a <*> go sh facts b
      SUnary op a -> SUnary op <$> go sh facts a
      SDelay a -> SDelay <$> go sh facts a
      SForce a -> SForce <$> go sh facts a
      SLam ps b ->
        let sh' = S.union sh (S.fromList ps)
         in SLam ps <$> go sh' (dropFacts (S.fromList ps) facts) b
      SBlock stmts body -> do
        (stmts', sh', facts') <- goStmts sh facts stmts
        SBlock stmts' <$> go sh' facts' body
      SCase scrut arms -> do
        scrut' <- go sh facts scrut
        arms' <- goArms sh facts scrut' [] arms
        pure (SCase scrut' arms')
      -- a structure's own division, `s.(/)`: at Int it traps as `/` does
      SProj a fs -> do
        a' <- go sh facts a
        when (take 1 (reverse fs) == ["/"]) $ note (preNote caller "a structure's (/)" "divisor != 0" BuiltinTrap)
        pure (SProj a' fs)
      SRec fs -> SRec <$> mapM (\(f, x) -> (,) f <$> go sh facts x) fs
      SUpd a us -> SUpd <$> go sh facts a <*> mapM (\(p, x) -> (,) p <$> go sh facts x) us
      STup xs -> STup <$> mapM (go sh facts) xs
      SList xs -> SList <$> mapM (go sh facts) xs
      SStrI segs -> SStrI <$> mapM seg segs
        where
          seg (SegExpr x) = SegExpr <$> go sh facts x
          seg s = pure s
      other -> pure other

    goStmts sh facts [] = pure ([], sh, facts)
    goStmts sh facts (SUnit (SApp (SVar "$ensure") q) : rest) = do
      st' <- settleEnsure sh facts q
      (rest', sh', facts') <- goStmts sh (facts ++ learned sh (conjuncts (canonLen ints sh q))) rest
      pure (SUnit st' : rest', sh', facts')
    goStmts sh facts (st : rest)
      | Just (bindIt, rhs) <- stmtRhs st,
        Just (c, msg) <- requireCall sh rhs = do
          (rhs', given) <- settleRequire sh facts c msg
          let st' = bindIt rhs'
              bound = case st of SBind x _ _ -> S.singleton x; SBindPat p _ -> pvars p; SUnit _ -> S.empty
              facts' = dropFacts bound facts ++ dropFacts bound given
          (rest', sh'', facts'') <- goStmts (S.union sh bound) facts' rest
          pure (st' : rest', sh'', facts'')
    goStmts sh facts (SBind x ps rhs : rest) = do
      -- A local function's own name and its parameters shadow contracted
      -- global names in its body, and what is known about their previous
      -- bindings. In a value's right side its name still is the previous
      -- binding, contract and facts included (Traverse.bindingScope).
      let inner | bindsFunction ps rhs = dropFacts (S.fromList (x : ps)) facts
                | otherwise = facts
      rhs' <- go (bindingScope sh x ps rhs) inner rhs
      let facts1 = dropFacts (S.singleton x) facts
          facts2 = case (ps, canonLen ints sh (unmark rhs')) of
            ([], SInt k) -> (SVar x, "==", SInt k) : facts1
            ([], SVar v) | not (S.member v sh) -> (SVar x, "==", SVar v) : facts1
            ([], SApp (SVar f) (SVar v))
              | f `elem` lengthAtoms, not (S.member f sh), v /= x -> (SVar x, "==", SApp (SVar f) (SVar v)) : facts1
            ([], c0) | x == resultVar, c <- stripMarks c0, fragA sh c, not (S.member x (varsA c)) -> (SVar x, "==", c) : facts1
            ([], _) -> chosenFacts sh facts x rhs' ++ facts1
            _ -> facts1
          lengths = case (ps,indexLength facts1 rhs') of
            ([],Just n) -> [(SApp (SVar "$indexLength") (SVar x),"==",SInt n)]
            _ -> []
          facts3 = lengths ++ facts2 ++ resultDom x ++ postFacts sh x ps rhs
          sh' = S.insert x sh
      (rest', sh'', facts') <- goStmts sh' facts3 rest
      pure (SBind x ps rhs' : rest', sh'', facts')
    goStmts sh facts (SBindPat p rhs : rest) = do
      rhs' <- go sh facts rhs
      let vs = pvars p
          sh' = S.union sh vs
      (rest', sh'', facts') <- goStmts sh' (dropFacts vs facts ++ unshadowed sh (patCtorFacts tab ints p)) rest
      pure (SBindPat p rhs' : rest', sh'', facts')
    goStmts sh facts (SUnit rhs : rest) = do
      rhs' <- go sh facts rhs
      (rest', sh'', facts') <- goStmts sh facts rest
      pure (SUnit rhs' : rest', sh'', facts')

    -- the generated `$result` takes the domain of the caller's own result
    resultDom x = case M.lookup caller (piPosts ints) of
      Just (DInt, _) | x == resultVar -> [intFact x]
      _ -> []
    -- `x = f args`, a saturated call of a function with a postcondition:
    -- the predicate holds of x after the bind
    postFacts sh x ps rhs = case (ps, spine (unmark rhs)) of
      ([], (h, args))
        | SVar f <- unmark h, not (S.member f sh), Just (dom, q) <- M.lookup f (piPosts ints),
          length args == length (M.findWithDefault [] f (piDoms ints)), not (null args) ->
            let q' = substV resultVar (SVar x) q
             in [intFact x | dom == DInt] ++ (if predFrag sh q' then unshadowed sh (conjuncts q') else [])
      _ -> []
    -- a postcondition at one return: proved, it costs nothing; decidably
    -- false, the unit is refused; otherwise one run-time check that blames
    -- the function itself (not its caller)
    settleEnsure sh facts q = do
      let qc = canonLen ints sh q
          shown = renderResult (renderP (named ints qc))
          unit = SVar "Unit"
      if entailsI DOther facts qc || impossible facts
        then note (preNote caller "ensures" shown Discharged) >> pure unit
        else if refutesI DOther facts qc
          then note (preNote caller "ensures" shown Refuted) >> pure unit
          else do
            note (preNote caller "ensures" shown RuntimeCheck)
            let text = SStrI [SegStr ("postcondition violated: " ++ piShown ints caller ++ " ensures " ++ shown ++ ", got result="), SegExpr (SVar resultVar)]
            pure (SCase q [(PCon "True" [], unit), (PWild, SApp (SVar "error") text)])
    renderResult = go
      where
        go str = case str of
          [] -> []
          _ | resultVar `isPrefixOf` str -> "result" ++ go (drop (length resultVar) str)
          c : r -> c : go r

    -- `require cond` (or `require cond message`): proved, it is Unit and
    -- costs nothing; decidably false, the unit is refused; otherwise one
    -- run-time check that names the caller. Returns the replacement and the
    -- facts it establishes (the condition holds after it, in every case).
    settleRequire sh facts c msg = do
      c' <- go sh facts c
      msg' <- traverse (go sh facts) msg
      let cc = canonLen ints sh c' -- read for proofs; the check runs c'
          decidable = predFrag sh cc
          shown = if decidable then renderP (named ints cc) else "condition"
          unit = SVar "Unit"
          given = learned sh (conjuncts cc)
          -- proved: the condition as written is a fact for the code generator
          proved = assumeAtoms (piAssume ints) caller sh S.empty (conjuncts (stripMarks c')) unit
      if decidable && entailsI DOther facts cc || impossible facts
        then note (preNote caller "require" shown Discharged) >> pure (proved, given)
        else if decidable && refutesI DOther facts cc
          then note (preNote caller "require" shown Refuted) >> pure (unit, given)
          else do
            note (preNote caller "require" shown RuntimeCheck)
            let text = SStrI ([SegStr ("requirement violated: " ++ shown ++ " (in " ++ piShown ints caller ++ ")")]
                               ++ maybe [] (\m -> [SegStr ": ", SegExpr m]) msg')
            pure (SCase c' [(PCon "True" [], unit), (PWild, SApp (SVar "error") text)], given)

    -- case arms: an int-literal arm on a var scrutinee adds v == k in
    -- the arm and v != k in all LATER arms; True/False arms on a
    -- comparison scrutinee add the comparison / its negation
    goArms _ _ _ _ [] = pure []
    goArms sh facts scrut prior ((p, body) : rest) = do
      body' <- go (S.union sh (pvars p)) (armFacts sh facts scrut prior p) body
      rest' <- goArms sh facts scrut (prior ++ [p]) rest
      pure ((p, body') : rest')
    -- what is known in the arm of p, once the patterns before it have failed
    armFacts sh facts scrut prior p =
      dropFacts vs facts ++ unshadowed sh (patCtorFacts tab ints p) ++ learned sh (patFacts scrutC p ++ negPrior scrutC p prior)
        ++ unshadowed sh (dropFacts (S.delete (tailVar p) vs) (listFacts scrut p prior))
      where
        vs = pvars p
        scrutC = canonLen ints sh scrut
    -- What a conditional may be: each value it chooses, with the facts of
    -- that choice, so `f (if n > 9 then 9 else n)` is settled arm by arm.
    -- An arm that binds a name is not opened: a predicate that mentions the
    -- name outside would read the wrong one.
    choices sh facts e = case unmark e of
      SCase scrut arms | all (S.null . pvars . fst) arms ->
        concat [ choices sh (armFacts sh facts scrut (map fst (take i arms)) p) b
               | (i, (p, b)) <- zip [0 ..] arms ]
      _ -> [(facts, e)]
    -- `x = if .. then 2 else 4`: x lies between the constants it is chosen
    -- from, and is not 0 when none of them is
    chosenFacts sh facts x rhs = case choices sh facts rhs of
      cs@(_ : _ : _)
        | Just ks <- mapM (\(known, c) -> evalR (rangeOf DOther) (constEnv known) (stripMarks c)) cs ->
            [(SVar x, ">=", SInt (minimum ks)), (SVar x, "<=", SInt (maximum ks))] ++ [(SVar x, "!=", SInt 0) | 0 `notElem` ks]
      _ -> []
    patFacts scrut (PInt k) | number scrut = [(scrut, "==", SInt k)]
    patFacts scrut@(SVar _) (PStr s) = [(scrut, "==", SStrI [SegStr s])]
    patFacts scrut (PVar v) | number scrut, S.notMember v (varsA scrut) = [(SVar v, "==", scrut)]
    patFacts scrut (PCon "True" []) = conjuncts scrut
    patFacts scrut (PCon "False" []) = negAtom scrut
    patFacts _ _ = []
    -- `Nil` means length 0; `_ :: r` means length (len r + 1), at least 1
    -- with no tail name; a fallback arm after one of them states the other.
    -- Only on a variable scrutinee that the pattern does not rebind.
    tailVar (PCon "Cons" [_, PVar r]) = r
    tailVar _ = ""
    listFacts (SVar v) p prior | not (S.member v (pvars p)) =
      let len x = SApp (SVar "listLen") (SVar x)
       in case p of
            PCon "Nil" [] -> [(len v, "==", SInt 0)]
            PCon "Cons" [_, PVar r] -> [(len v, "==", SBin "+" (len r) (SInt 1))]
            PCon "Cons" [_, _] -> [(len v, ">=", SInt 1)]
            _ | simpleP p, any isNil prior -> [(len v, ">=", SInt 1)]
              | simpleP p, any isCons prior -> [(len v, "==", SInt 0)]
            _ -> []
    listFacts _ _ _ = []
    simpleP = \case PWild -> True; PVar _ -> True; _ -> False
    isNil = \case PCon "Nil" [] -> True; _ -> False
    isCons = \case PCon "Cons" [_, _] -> True; _ -> False
    -- what the arms before p say of the value, by its name in this one
    negPrior scrut p prior =
      dropFacts (pvars p) (concat [negAtom scrut | PCon "True" [] <- prior] ++ concat [conjuncts scrut | PCon "False" [] <- prior])
        ++ [(value, "!=", k) | value <- names, k <- [SInt n | PInt n <- prior] ++ [SStrI [] | PStr "" <- prior]]
      where names = [SVar v | PVar v <- [p]] ++ [scrut | number scrut, S.disjoint (varsA scrut) (pvars p)]
    number = \case { SVar _ -> True; e -> hasLenA e }

    -- An index must lie in 0 .. the length, less 1. One that the facts put outside is
    -- refused, as any precondition that is false where it is reached; one that they do
    -- not place is tested at run time and listed, as an open precondition is (v1.0
    -- semantics §7, decided 2026-12-25); see IndexTrap for Builtin.
    -- The answer says which halves are left open: the lower bound, the upper one
    -- (nothing reads it yet; it is what a test of the open half alone would need).
    checkIndex sh facts name xs i =
      let env = M.fromList [(x,k) | (SVar x,"==",SInt k) <- facts]
          size = indexLength facts xs
          misses index = unless (impossible facts) $
            note (preNote caller name ("i >= 0 and i < " ++ maybe lengthOf show size) Refuted) {pnGiven = Just ("i", index)}
      in case evalA env (stripMarks i) of
        Just k | k < 0 || maybe False (k >=) size -> closed <$ misses (show k)
        Just _ | Just _ <- size -> pure closed
        _ | predFrag sh low, refutesI DInt facts low || predFrag sh high && refutesI DInt facts high -> closed <$ misses (renderP (stripMarks i))
          | lowHolds, highHolds -> pure closed
          | impossible facts -> pure closed
          | otherwise -> (not lowHolds, not highHolds) <$ note (preNote caller name ("i >= 0 and i < " ++ maybe lengthOf show size) IndexTrap)
          where lowHolds = predFrag sh low && entailsI DInt facts low
                highHolds = predFrag sh high && entailsI DInt facts high
                low = canonLen ints sh (SBin ">=" i (SInt 0))
                high = canonLen ints sh (SBin "<" i (maybe (SApp (SVar "$indexLength") (unmark xs)) SInt size))
      where lengthOf = case stripMarks xs of { SVar v -> "len " ++ v; _ -> "its length" }
            closed = (False, False)

    -- the operations that take one index: where it and what it reads stand among the
    -- arguments
    indexed f args = case (f, args) of
      ("String.at", xs : i : _) -> Just (xs, i)
      ("Vector.get", i : xs : _) -> Just (xs, i)
      ("Vector.set", i : _ : xs : _) -> Just (xs, i)
      _ -> Nothing
    -- An open index gets no test here. The operation tests its own index and
    -- stops with the words of a failed precondition (runtime/prims.inc,
    -- fpr_trap_at), so a second test where it is used buys only the caller's
    -- name in the reason. Measured on tests/cases/kernel_costs.fpr, that second
    -- test cost 15% more instructions on RV64 and 72% on RV32 for a string scan,
    -- and it hid the loop from the scan specialisation. It is not paid.

    -- an index into a linear vector, which the run-time always tests itself
    mayMiss name = note (preNote caller name "i >= 0 and i < its length" IndexTrap)

    goSpine sh facts e = do
      let (h, args) = spine e
      args' <- mapM (go sh facts) args
      case (unmark h,args') of
        (SVar f,_) | S.member f sh -> pure ()
        (SVar f,_) | f `elem` ["Vector.Lin.get","Vector.Lin.set"] -> mayMiss f
        _ -> pure ()
      case unmark h of
        SVar f | not (S.member f sh), Just at <- indexed f args' -> do
          let (xs, i) = at
          _ <- checkIndex sh facts f xs i
          pure (foldl' SApp h args')
        SVar f
          | not (S.member f sh),
            Just pres <- M.lookup f tab -> do
              -- The result itself may be a function. Its overapplied
              -- arguments belong to a later boundary: evaluate them only
              -- after the checked declared prefix has called f.
              let (given, trailing) = splitAt (length pres) args'
              -- Each occurrence has its own proof name: even identical calls
              -- may have effects and return different values. Emit the original
              -- arguments in their original order, with their checks intact.
              let proof i source value =
                    let name = "argument " ++ show (i + 1 :: Int)
                        result = postFacts sh name [] source
                        literal = case unmark source of
                          SList _ -> True
                          SStrI _ -> True
                          SVar "Nil" -> S.notMember "Nil" sh
                          _ -> False
                        size = [(SApp (SVar "$indexLength") (SVar name), "==", SInt n)
                               | literal, Just n <- [indexLength [] source]]
                     in (if null result && null size then value else SVar name, result ++ size)
                  proofs = zipWith3 proof [0..] args given
                  callFacts = facts ++ concatMap snd proofs
                  intParams = M.findWithDefault [] f (piDoms ints)
                  givenAt = M.fromList (zip [0 :: Int ..] (map fst proofs))
                  supplied = length given
                  later = deferred supplied pres
              obs <- forM (zip3 [0 :: Int ..] (zip given (map fst proofs)) pres) $ \(i, (arg, proofArg), mpre) ->
                case mpre of
                  Nothing -> pure (i, arg, Nothing)
                  -- it names an argument a partial application has not
                  -- supplied: the checked entry checks it at saturation
                  Just _ | i `elem` later -> pure (i, arg, Nothing)
                  Just (pn, p0) -> do
                    let exact = case drop i intParams of d : _ -> d; [] -> DOther
                        resolved x = canonLen ints sh <$> resolveRefs (`M.lookup` givenAt) (substV pn x p0)
                    settled <- settleArgument sh callFacts caller f pn exact (substV pn (SVar pn) p0) RuntimeCheck resolved proofArg
                    pure (i, arg, if settled then Nothing else Just (pn, p0))
              let target = if entryNeeded pres supplied
                             then checkedName f supplied else f
              checkedValueNotes f (drop supplied pres ++ [pres !! i | i <- later])
              checked <- buildChecked ints f caller target obs
              pure (foldl' SApp checked trailing)
        SVar f
          | not (S.member f sh),
            not (M.member f tab),
            Just (open, i, pn, exact, p0) <- M.lookup f builtinPres ->
              case drop i args' of
                arg : _ -> do
                  let resolved x = Just (canonLen ints sh (substV pn x p0))
                  _ <- settleArgument sh facts caller f pn exact p0 open resolved arg
                  pure (foldl' SApp h args')
                [] -> do
                  note (preNote caller f (renderP p0 ++ ", for " ++ argName pn ++ " not given at the call") open)
                  pure (foldl' SApp h args')
        _ -> do
          h' <- go sh facts h
          pure (foldl' SApp h' args')

    -- One argument's obligation: proved when each value the argument may be
    -- satisfies it, false when none does, `open` otherwise. The answer says
    -- whether anything is left to check.
    settleArgument sh facts who f pn exact shown open resolved arg
      | always entailsI = True <$ tell (case cases of [(_, Just p)] -> renderP p; _ -> renderP shown) Discharged
      | always refutesI = True <$ note (preNote who f (renderP shown) Refuted) {pnGiven = case cases of [_] -> Just (pn, renderP arg); _ -> Nothing}
      | otherwise = False <$ tell (renderP shown ++ (if open == Unproved then given else "")) open
      where
        cases = [(known, resolved x) | (known, x) <- choices sh facts arg]
        always test = and [maybe False (\p -> predFrag sh p && test exact known p) q || impossible known | (known, q) <- cases]
        given = case cases of [_] -> ", given " ++ renderP arg; _ -> ""
        tell p = note . preNote who f p

    checkedValueNotes f pres = mapM_ report [p | Just (_, p) <- pres]
      where report p = note (preNote caller f (renderP p) RuntimeCheck)

-- Bind arguments once, in source order, before checking them in parameter
-- order. This matters for effectful expressions and for partial calls:
-- creating a direct named PAP evaluates/checks its supplied arguments
-- immediately; its eventual invocation must neither repeat nor reorder
-- them. Escaped values enter their checked function only at saturation.
buildChecked :: PreInts -> Name -> Name -> Name -> [(Int, SExpr, Maybe (Name, SExpr))] -> PM SExpr
buildChecked ints f caller target obs
  | not (any (hasPre . third) obs) = pure (foldl' SApp (SVar target) [a | (_, a, _) <- obs])
  | otherwise = do
      bound <- forM obs $ \(_, arg, mchk) -> do
        t <- freshV
        pure (t, arg, mchk)
      let call = foldl' SApp (SVar target) [SVar t | (t, _, _) <- bound]
          checks = [(t, pn, p0) | (t, _, Just (pn, p0)) <- bound]
          temps = M.fromList [(i, SVar t) | ((i, _, _), (t, _, _)) <- zip obs bound]
          wrap (t, pn, p0) body =
            SCase
              (maybe p0 id (resolveRefs (`M.lookup` temps) (substV pn (SVar t) p0)))
              [ (PCon "True" [], body),
                ( PWild,
                  SApp (SVar "error")
                    (SStrI
                      [ SegStr ("precondition violated: " ++ piShown ints f ++ " requires (" ++ renderP (named ints p0) ++ "), got " ++ pn ++ "="),
                        SegExpr (SVar t),
                        SegStr (" (in " ++ piShown ints caller ++ ")")
                      ])
                )
              ]
      pure (SBlock [SBind t [] arg | (t, arg, _) <- bound] (foldr wrap call checks))
  where third (_, _, x) = x

-- `require cond` / `require cond message`, unless a local binding named
-- require shadows the builtin
requireCall :: S.Set Name -> SExpr -> Maybe (SExpr, Maybe SExpr)
requireCall sh e
  | S.member "require" sh = Nothing
  | otherwise = case spine (unmark e) of
      (h, [c]) | isRequire h -> Just (c, Nothing)
      (h, [c, m]) | isRequire h -> Just (c, Just m)
      _ -> Nothing
  where
    isRequire h = case unmark h of SVar "require" -> True; _ -> False

-- an expression without its source marks, as far as a predicate reaches
stripMarks :: SExpr -> SExpr
stripMarks = \case
  SMark _ e -> stripMarks e
  SBin op a b -> SBin op (stripMarks a) (stripMarks b)
  SApp a b -> SApp (stripMarks a) (stripMarks b)
  e -> e

-- a block statement's right-hand side, with a way to rebuild the statement
stmtRhs :: SStmt -> Maybe (SExpr -> SStmt, SExpr)
stmtRhs = \case
  SBind x [] rhs -> Just (SBind x [], rhs)
  SBindPat p rhs -> Just (SBindPat p, rhs)
  SUnit rhs -> Just (SUnit, rhs)
  _ -> Nothing

-- is an arg expression inside the arithmetic fragment (so substituting
-- it into a predicate keeps the predicate decidable)?
fragA :: S.Set Name -> SExpr -> Bool
fragA sh = \case
  SVar _ -> True
  SInt _ -> True
  e | Just _ <- truncConst e -> True
  SApp (SVar f) (SVar _) -> f `elem` lengthAtoms && not (S.member f sh)
  SBin op a b | op `elem` ["+", "-", "*"] -> fragA sh a && fragA sh b
  SUnary "-" a -> fragA sh a
  _ -> False

-- every comparison side of a predicate is in the fragment
predFrag :: S.Set Name -> SExpr -> Bool
predFrag sh = \case
  SBin op a b | op `elem` ["and", "or"] -> predFrag sh a && predFrag sh b
  SBin op a b | op `elem` cmpOps -> fragA sh a && fragA sh b
  _ -> False

-- replace each earlier-parameter reference `$argJ.x`; Nothing when one has
-- no replacement (the predicate cannot be stated there)
resolveRefs :: (Int -> Maybe SExpr) -> SExpr -> Maybe SExpr
resolveRefs f = go
  where
    go = \case
      SVar n | Just j <- argIndex n -> f j
      SBin op a b -> SBin op <$> go a <*> go b
      SUnary op a -> SUnary op <$> go a
      SApp a b -> SApp <$> go a <*> go b
      e -> Just e

-- facts that spell a locally rebound length function are not length facts
unshadowed :: S.Set Name -> [Atom] -> [Atom]
unshadowed sh = filter (\at -> not (any (`S.member` sh) [f | f <- lengthAtoms, f `S.member` atomVars at]))

-- What is known where a condition holds (`conjuncts`), or does not (`negAtom`), with
-- what a comparison to a literal string or list says of a length: `s == "abc"` that it
-- is 3, `s != ""` that it is not 0.
learned :: S.Set Name -> [Atom] -> [Atom]
learned sh atoms = unshadowed sh (atoms ++ [at | (a, op, b) <- atoms, at <- counted op (unmark a) (unmark b) ++ counted op (unmark b) (unmark a)])
  where
    counted op (SVar v) e
      | Just n <- indexLength [] e, op == "==" || op == "!=" && n == 0 = [(SApp (SVar "$indexLength") (SVar v), op, SInt n)]
    counted _ _ _ = []
