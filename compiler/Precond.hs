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
    preTable,
    preInts,
    assumeAtoms,
    refinedTable,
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
    refusals,
    renderP,
    conjuncts,
    entails,
    applyPreconds,
    entryNeeded,
    checkedName,
  )
where

import Control.Monad (forM)
import Control.Monad.State.Strict
import Data.List (foldl', isPrefixOf, isSuffixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import Frontend.Syntax
import Frontend.Traverse (bindingScope, bindsFunction, patVars, stripPosTops, transformE, unmark)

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
    -- Postconditions (Int amendment A5): a function whose result type is a
    -- refined alias ensures its predicate, over `$result`, in the result's
    -- numeric domain. Checked at each return, a fact at each call site.
    piPosts :: M.Map Name (NumDom, SExpr)
  }

preInts :: [STop] -> PreInts
preInts tops = PreInts (M.fromList [(n, map domOf tys) | TSig n (tys, _) _ <- tops]) (lengthFunctions tops) False
  (M.fromList [(n, (domOf r, q)) | TSig n (_, r) pres <- tops, Just (k, q) <- pres, k == ensuresKey])

noInts :: PreInts
noInts = PreInts M.empty M.empty False M.empty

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
          (PWild, SApp (SVar "error") (SStrI [SegStr "", SegStr (renderP (SBin op l r) ++ " (in " ++ caller ++ ")")]))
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
-- the accumulator loop std/list's `length` uses. Only proofs read this; the
-- code calls the function as written.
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
      _ -> Nothing
    grow m =
      let m' = M.union m (M.fromList [(f, b) | (f, x, body) <- unary, Just b <- [direct m x body]])
       in if M.size m' == M.size m then m else grow m'

-- read a recognised length function as the primitive it equals (unless a
-- local binding shadows its name), for facts and goals only
canonLen :: PreInts -> S.Set Name -> SExpr -> SExpr
canonLen ints sh = go
  where
    go = \case
      SApp (SVar f) a | not (S.member f sh), Just b <- M.lookup f (piLens ints) -> SApp (SVar b) (go (unmark a))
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

newCtor :: Name -> Name
newCtor c = "$new:" ++ c

-- a generated name shown as the source name
plainName :: Name -> Name
plainName n = if "$new:" `isPrefixOf` n then drop 5 n else n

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
data PreStatus = Discharged | RuntimeCheck | BuiltinTrap | Refuted | Unproved deriving (Eq)

data PreNote = PreNote
  { pnCaller :: Name,
    pnCallee :: Name,
    pnPred :: String,
    pnStatus :: PreStatus
  }

renderNote :: PreNote -> String
renderNote (PreNote caller callee p st) =
  if callee == "require"
    then "precond: " ++ caller ++ ": require (" ++ p ++ "): " ++ s
    else if callee == "ensures"
    then "precond: " ++ caller ++ " ensures (" ++ p ++ "): " ++ s
    else "precond: " ++ caller ++ " -> " ++ plainName callee ++ " requires (" ++ p ++ "): " ++ s
  where
    s = case st of
      Discharged -> "discharged statically"
      RuntimeCheck -> "runtime check inserted"
      BuiltinTrap -> "runtime trap (builtin)"
      Refuted -> "always false here (refused)"
      Unproved -> "not proved here (refused: a builtin precondition is compile-time only)"

-- What is refused: a precondition proved FALSE where it is reached (v1.0
-- semantics §7 rule 2; `1 / 0` does not compile).  Such a site carries no
-- run-time check, so every consumer of applyPreconds must report these.
refusals :: [PreNote] -> [String]
refusals notes =
  [ if pnCallee n == "require"
      then pnCaller n ++ ": require (" ++ pnPred n ++ ") is false here"
      else if pnCallee n == "ensures"
      then pnCaller n ++ ": the result type ensures (" ++ pnPred n ++ "), which is false at this return"
      else pnCaller n ++ ": " ++ plainName (pnCallee n) ++ " requires (" ++ pnPred n ++ "), which is false here"
    | n <- notes, pnStatus n == Refuted
  ]
  ++
  [ pnCaller n ++ ": " ++ plainName (pnCallee n) ++ " requires (" ++ pnPred n ++ "), which is not proved here"
      ++ " (a builtin's precondition is checked at compile time only: guard the call, or state it as a precondition of " ++ pnCaller n ++ ")"
    | n <- notes, pnStatus n == Unproved
  ]

-- Builtin preconditions: (index of the constrained argument, its name, the
-- predicate over it).  Proved at compile time from the same facts as a
-- user precondition; there is no run-time tier, so an unproved site is
-- refused (Unproved).  A builtin listed here may only be called with that
-- argument supplied: as a value or a partial application short of it,
-- nothing could prove it, so that use is refused too.
builtinPres :: M.Map Name (Int, Name, SExpr)
builtinPres = M.fromList
  [ (w ++ "." ++ op, (1, "k", inRange n))
    | (w, n) <- [("I32", 32), ("I64", 64)], op <- ["shl", "shrU", "shr"] ]
  where
    inRange n = SBin "and" (SBin ">=" (SVar "k") (SInt 0)) (SBin "<" (SVar "k") (SInt n))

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
  SApp (SVar f) a | f `elem` ("len" : lenFns) || "$len:" `isPrefixOf` f -> "len " ++ renderP a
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
  _ -> []

negAtom :: SExpr -> [Atom]
negAtom e = case e of
  SBin op a b | Just op' <- lookup op negs -> [(a, op', b)]
  _ -> []
  where
    negs = [("==", "!="), ("!=", "=="), ("<", ">="), (">=", "<"), (">", "<="), ("<=", ">")]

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
    opposite = [("==", "!="), ("!=", "=="), ("<", ">="), (">=", "<"), (">", "<="), ("<=", ">")]

entails :: [Atom] -> SExpr -> Bool
entails = entailsI DOther

-- The domain is that of the parameter the predicate constrains. In Int,
-- arithmetic is exact and offset reasoning applies; otherwise arithmetic is
-- evaluated in the domain's range and offset reasoning applies only to
-- atoms that are exact on their own.
entailsI :: NumDom -> [Atom] -> SExpr -> Bool
entailsI exact facts p = case p of
  SApp (SApp (SVar "and2") a) b -> entailsI exact facts a && entailsI exact facts b
  SApp (SApp (SVar "or2") a) b -> entailsI exact facts a || entailsI exact facts b
  SBin "and" a b -> entailsI exact facts a && entailsI exact facts b
  SBin "or" a b -> entailsI exact facts a || entailsI exact facts b
  SBin op a b | op `elem` cmpOps -> atomEnt (a, op, b) || linear (a, op, b)
  _ -> False
  where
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
    linear at = (exact == DInt || exactAtom facts at) && diffEntails [f | f <- facts, exactAtom facts f] at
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
-- Anything with two same-signed terms or a coefficient other than 1 is
-- not a difference constraint and contributes nothing.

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
      SApp (SVar f) (SVar _) -> f `elem` lenFns
      _ -> False
    known v = any (\case (SVar u, "int", _) -> u == v; _ -> False) facts
    plainVars = \case
      SVar v -> S.singleton v
      SBin _ a b -> plainVars a `S.union` plainVars b
      _ -> S.empty

hasLenA :: SExpr -> Bool
hasLenA = \case
  SApp (SVar f) (SVar _) -> f `elem` lenFns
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
  SApp (SVar f) (SVar x) | f `elem` lenFns -> Just (M.singleton (TL x) 1, 0)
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
    edges0 = [e | f <- facts, c <- consOf f, Just e <- [edgeOf c]]
    -- On integers, `x != c` beside a bound `x >= c` (or `x <= c`) tightens
    -- it by one: `i >= 0` and `i != 0` give `i >= 1`.
    factEdges = edges0 ++ concat [tighten t c | (l, "!=", r) <- facts, Just (t, c) <- [single l r]]
    single l r = case (consOf (l, "<=", r), consOf (r, "<=", l)) of
      ([(m, c)], _) | [(t, 1)] <- M.toList m -> Just (t, c)
      (_, [(m, c)]) | [(t, 1)] <- M.toList m -> Just (t, c)
      _ -> Nothing
    tighten t c =
      let nodes = S.toList (S.fromList (Nothing : Just t : concat [[a, b] | (a, b, _) <- edges0]))
          dist = closure nodes edges0
       in [(Just t, Nothing, negate c - 1) | M.lookup (Just t, Nothing) dist == Just (negate c)]
            ++ [(Nothing, Just t, c - 1) | M.lookup (Nothing, Just t) dist == Just c]
    proves at =
      let goals = map edgeOf (consOf at)
       in not (null goals) && all (maybe False closedBy) goals
    closedBy (u, v, c) =
      let nodes = S.toList (S.fromList (Nothing : u : v : concat [[a, b] | (a, b, _) <- factEdges]))
          lens = [(Just t, Nothing, 0) | Just t@(TL _) <- nodes] -- a length is never negative
          dist = closure nodes (factEdges ++ lens)
          d a b = M.lookup (a, b) dist
       in consistent nodes d && maybe False (<= c) (d u v)
    consistent nodes d = all (\n -> maybe True (>= 0) (d n n)) nodes

-- all-pairs shortest paths (Floyd-Warshall); a missing pair is unbounded
closure :: [Maybe Term] -> [Edge] -> M.Map (Maybe Term, Maybe Term) Integer
closure nodes edges = foldl' via start nodes
  where
    start =
      M.fromListWith min ([((n, n), 0) | n <- nodes] ++ [((a, b), w) | (a, b, w) <- edges])
    via dist k =
      M.fromListWith min
        ( M.toList dist
            ++ [ ((i, j), dik + dkj)
                 | i <- nodes,
                   Just dik <- [M.lookup (i, k) dist],
                   j <- nodes,
                   Just dkj <- [M.lookup (k, j) dist]
               ]
        )

--------------------------------------------------------------------------------
-- the pass
--------------------------------------------------------------------------------

data PEnv = PEnv {pFresh :: Int, pNotes :: [PreNote]}

type PM = State PEnv

freshV :: PM Name
freshV = do
  s <- get
  put s {pFresh = pFresh s + 1}
  -- '$' cannot occur in a source identifier. A user binding named pcv0
  -- must not capture a generated check (or be captured by its let).
  pure ("$pcv" ++ show (pFresh s))

note :: PreNote -> PM ()
note n = modify (\s -> s {pNotes = n {pnCallee = plainName (pnCallee n)} : pNotes s})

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
            (g', sh, facts) <- guards n shadow (ownFacts n pats ++ fall) g
            body' <- goE tab ints n sh facts (ensureReturns n (S.union shadow rebound) body)
            pure (g', entry body')
          ((g', body'), PEnv _ ns) = runState rewrite (PEnv 0 [])
       in (TBind n pats g' body', reverse ns)
    top _ (TEval body) =
      let (body', PEnv _ ns) = runState (goE tab ints "<eval>" S.empty [] body) (PEnv 0 [])
       in (TEval body', reverse ns)
    top _ (TStruct n sigs fs) =
      let field (f, body) =
            let (body', PEnv _ ns) = runState (goE tab ints (n ++ "." ++ f) S.empty [] body) (PEnv 0 [])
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
          pure (GBool e', sh, facts ++ unshadowed sh (conjuncts (canonLen ints sh e)))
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
            (body, PEnv _ ns) = runState (buildChecked n "higher-order call" n obs) (PEnv 0 [])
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
        ++ concatMap (patCtorFacts tab ints) pats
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
      SVar f | not (S.member f sh), not (M.member f tab), Just (_, pn, p0) <- M.lookup f builtinPres ->
        do note (PreNote caller f (renderP p0 ++ ", for " ++ argName pn ++ " not given at the call") Unproved)
           pure e
      SBin "!" xs i -> do
        checkIndex facts "(!)" xs i
        SBin "!" <$> go sh facts xs <*> go sh facts i
      -- builtin axiom: the divisor of / must be nonzero.  Analyzed and
      -- reported; the dynamic tier is the runtime's existing trap (no
      -- wrapper: / is TYPE-dispatched after this pass).
      SBin op a b | op `elem` ["/", "%"] -> do
        a' <- go sh facts a
        b' <- go sh facts b
        let bc = canonLen ints sh b'
            p = SBin "!=" bc (SInt 0)
            callee = "(" ++ op ++ ")"
        if fragA sh bc && entails facts p
          then note (PreNote caller callee (renderP p) Discharged)
          else if fragA sh bc && refutes facts p
            then note (PreNote caller callee "divisor != 0" Refuted)
            else note (PreNote caller callee "divisor != 0" BuiltinTrap)
        pure (SBin op a' b')
      _ | Just (c, msg) <- requireCall sh e -> fst <$> settleRequire sh facts c msg
      SBin "|>" _ _ -> goSpine sh facts e
      SApp _ _ -> goSpine sh facts e
      SMark o e -> SMark o <$> go sh facts e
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
      SProj a fs -> flip SProj fs <$> go sh facts a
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
      (rest', sh', facts') <- goStmts sh (facts ++ unshadowed sh (conjuncts (canonLen ints sh q))) rest
      pure (SUnit st' : rest', sh', facts')
    goStmts sh facts (st : rest)
      | Just (bindIt, rhs) <- stmtRhs st,
        Just (c, msg) <- requireCall sh rhs = do
          (rhs', learned) <- settleRequire sh facts c msg
          let st' = bindIt rhs'
              bound = case st of SBind x _ _ -> S.singleton x; SBindPat p _ -> pvars p; SUnit _ -> S.empty
              facts' = dropFacts bound facts ++ dropFacts bound learned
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
              | f `elem` lenFns, not (S.member f sh), v /= x -> (SVar x, "==", SApp (SVar f) (SVar v)) : facts1
            ([], c0) | x == resultVar, c <- stripMarks c0, fragA sh c, not (S.member x (varsA c)) -> (SVar x, "==", c) : facts1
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
          shown = renderResult (renderP qc)
          unit = SVar "Unit"
      if entailsI DOther facts qc
        then note (PreNote caller "ensures" shown Discharged) >> pure unit
        else if refutesI DOther facts qc
          then note (PreNote caller "ensures" shown Refuted) >> pure unit
          else do
            note (PreNote caller "ensures" shown RuntimeCheck)
            let text = SStrI [SegStr ("postcondition violated: " ++ caller ++ " ensures " ++ shown ++ ", got result="), SegExpr (SVar resultVar)]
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
          shown = if decidable then renderP cc else "condition"
          unit = SVar "Unit"
          learned = unshadowed sh (conjuncts cc)
          -- proved: the condition as written is a fact for the code generator
          proved = assumeAtoms (piAssume ints) caller sh S.empty (conjuncts (stripMarks c')) unit
      if decidable && entailsI DOther facts cc
        then note (PreNote caller "require" shown Discharged) >> pure (proved, learned)
        else if decidable && refutesI DOther facts cc
          then note (PreNote caller "require" shown Refuted) >> pure (unit, learned)
          else do
            note (PreNote caller "require" shown RuntimeCheck)
            let text = SStrI ([SegStr ("requirement violated: " ++ shown ++ " (in " ++ caller ++ ")")]
                               ++ maybe [] (\m -> [SegStr ": ", SegExpr m]) msg')
            pure (SCase c' [(PCon "True" [], unit), (PWild, SApp (SVar "error") text)], learned)

    -- case arms: an int-literal arm on a var scrutinee adds v == k in
    -- the arm and v != k in all LATER arms; True/False arms on a
    -- comparison scrutinee add the comparison / its negation
    goArms _ _ _ _ [] = pure []
    goArms sh facts scrut prior ((p, body) : rest) = do
      let vs = pvars p
          scrutC = canonLen ints sh scrut
          armFacts = dropFacts vs facts ++ unshadowed sh (patFacts scrutC p ++ patCtorFacts tab ints p ++ negPrior scrutC prior)
            ++ unshadowed sh (dropFacts (S.delete (tailVar p) vs) (listFacts scrut p prior))
          sh' = S.union sh vs
      body' <- go sh' armFacts body
      rest' <- goArms sh facts scrut (prior ++ [p]) rest
      pure ((p, body') : rest')
    patFacts (SVar v) (PInt k) = [(SVar v, "==", SInt k)]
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
    negPrior (SVar v) prior = [(SVar v, "!=", SInt k) | PInt k <- prior]
    negPrior scrut prior =
      concat
        [ negAtom scrut | PCon "True" [] <- prior
        ]
        ++ concat [conjuncts scrut | PCon "False" [] <- prior]

    -- Unknown lengths and dynamic indices keep the runtime bounds check.
    checkIndex facts name xs i =
      let env = M.fromList [(x,k) | (SVar x,"==",SInt k) <- facts]
          size = indexLength facts xs
      in case evalA env (stripMarks i) of
        Just k | k < 0 || maybe False (k >=) size ->
          note (PreNote caller name ("index " ++ show k ++ " out of bounds" ++ maybe "" (\n -> " for length " ++ show n) size) Refuted)
        _ -> pure ()

    goSpine sh facts e = do
      let (h, args) = spine e
      args' <- mapM (go sh facts) args
      case (unmark h,args') of
        (SVar f,_) | S.member f sh -> pure ()
        (SVar "String.at",xs:i:_) -> checkIndex facts "String.at" xs i
        (SVar "Vector.get",i:xs:_) -> checkIndex facts "Vector.get" xs i
        (SVar "Vector.set",i:_:xs:_) -> checkIndex facts "Vector.set" xs i
        _ -> pure ()
      case unmark h of
        SVar f
          | not (S.member f sh),
            Just pres <- M.lookup f tab -> do
              -- The result itself may be a function. Its overapplied
              -- arguments belong to a later boundary: evaluate them only
              -- after the checked declared prefix has called f.
              let (given, trailing) = splitAt (length pres) args'
              let intParams = M.findWithDefault [] f (piDoms ints)
                  givenAt = M.fromList (zip [0 :: Int ..] given)
              let supplied = length given
                  later = deferred supplied pres
              obs <- forM (zip3 [0 :: Int ..] given pres) $ \(i, arg, mpre) ->
                case mpre of
                  Nothing -> pure (i, arg, Nothing)
                  -- it names an argument a partial application has not
                  -- supplied: the checked entry checks it at saturation
                  Just _ | i `elem` later -> pure (i, arg, Nothing)
                  Just (pn, p0) -> do
                    let exact = case drop i intParams of d : _ -> d; [] -> DOther
                        resolved = canonLen ints sh <$> resolveRefs (`M.lookup` givenAt) (substV pn arg p0)
                        p = maybe p0 id resolved
                        decidable = maybe False (predFrag sh) resolved
                    if decidable && entailsI exact facts p
                      then do
                        note (PreNote caller f (renderP p) Discharged)
                        pure (i, arg, Nothing)
                      else if decidable && refutesI exact facts p
                      then do
                        note (PreNote caller f (renderP (substV pn (SVar pn) p0) ++ ", given " ++ renderP arg) Refuted)
                        pure (i, arg, Nothing)
                      else do
                        note (PreNote caller f (renderP (substV pn (SVar pn) p0)) RuntimeCheck)
                        pure (i, arg, Just (pn, p0))
              let target = if entryNeeded pres supplied
                             then checkedName f supplied else f
              checkedValueNotes f (drop supplied pres ++ [pres !! i | i <- later])
              checked <- buildChecked f caller target obs
              pure (foldl' SApp checked trailing)
        SVar f
          | not (S.member f sh),
            not (M.member f tab),
            Just (i, pn, p0) <- M.lookup f builtinPres ->
              case drop i args' of
                arg : _ -> do
                  let p = canonLen ints sh (substV pn arg p0)
                      decidable = predFrag sh p
                      shown = renderP p0 ++ ", given " ++ renderP arg
                  if decidable && entailsI DInt facts p
                    then note (PreNote caller f (renderP p) Discharged)
                    else if decidable && refutesI DInt facts p
                      then note (PreNote caller f shown Refuted)
                      else note (PreNote caller f shown Unproved)
                  pure (foldl' SApp h args')
                [] -> do
                  note (PreNote caller f (renderP p0 ++ ", for " ++ argName pn ++ " not given at the call") Unproved)
                  pure (foldl' SApp h args')
        _ -> do
          h' <- go sh facts h
          pure (foldl' SApp h' args')

    checkedValueNotes f pres = mapM_ report [p | Just (_, p) <- pres]
      where report p = note (PreNote caller f (renderP p) RuntimeCheck)

-- Bind arguments once, in source order, before checking them in parameter
-- order. This matters for effectful expressions and for partial calls:
-- creating a direct named PAP evaluates/checks its supplied arguments
-- immediately; its eventual invocation must neither repeat nor reorder
-- them. Escaped values enter their checked function only at saturation.
buildChecked :: Name -> Name -> Name -> [(Int, SExpr, Maybe (Name, SExpr))] -> PM SExpr
buildChecked f caller target obs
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
                      [ SegStr ("precondition violated: " ++ plainName f ++ " requires (" ++ renderP p0 ++ "), got " ++ pn ++ "="),
                        SegExpr (SVar t),
                        SegStr (" (in " ++ caller ++ ")")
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
  SApp (SVar f) (SVar _) -> f `elem` lenFns && not (S.member f sh)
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
unshadowed sh = filter (\at -> not (any (`S.member` sh) [f | f <- lenFns, f `S.member` atomVars at]))
