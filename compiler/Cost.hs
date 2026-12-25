{-# LANGUAGE LambdaCase #-}

-- Cost.hs -- symbolic resource equations over the Core every unit is
-- generated from (docs/2026-10-02-RESOURCE-BOUNDS.md, stage 1).
--
-- Every function gets two upper bounds in its own parameters:
--
--   work  f   abstract operations: each arithmetic/compare/projection/
--             tag test, each call, each allocation is one unit
--   alloc f   bytes requested from the allocator: a constructor cell is
--             8 (header) + 8 per field, exactly what runtime/fpr.h lays
--             out; the allocator's own block preheader and rounding are
--             the target manifest's business (stage 3)
--
-- The transfer function is one case per Core construct.  Recursion is
-- bounded by the frontend's VERIFIED measures only (Safety.measureCheck):
-- a measured group with at most one recursive call per path costs
-- (measure/step + 1) x the largest per-call body in the group. Body costs
-- may depend only on invariant parameters; a changing argument needs an
-- additional recurrence proof. Unsupported recursion is the opaque term
-- w(f) for both quantities.  A call through a function-valued PARAMETER
-- is the variable `work p` / `alloc p` until the caller supplies the
-- argument.  A primitive without a declared cost is w(prim).  Nothing is
-- guessed: every unknown stays visible in the equation.
--
-- Sizes: an Int parameter is its value; a parameter descended on
-- structurally is `len p`.  Arguments to callees substitute into the
-- callee's equation when they are linear in the caller's parameters;
-- anything else is the opaque `?`.
module Cost (costModel, Cost (..), CostEq (..), Declared (..), Verdict (..), Prices (..), Numbers (..), numbersOn, assuming, costProgram, costProgramFor, costProgramForWithSizes, costQueries, simplifyCost, substituteCost, rebindSizeBound, checkBoundsAssuming, declaredBounds, checkBounds, checkBoundsWith, checkBoundsUnderWith, renderVerdict, substCoefs, coefsIn, resolvePrims, evalConst, omegas, prettyCost, inSourceNames, nameFields, renderReport, hasOmega, primAllocates, allocGrows) where

import Core.Reachability (reachableFrom)
import Data.Graph (SCC (..), stronglyConnComp)
import Data.Char (isDigit)
import Data.List (intercalate, isPrefixOf, isSuffixOf, nub, sort, sortOn, stripPrefix)
import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import Data.Ratio (denominator, numerator)
import Core.Syntax (Core(..), Name, Prog, definitionReferences, spineOf)
import Core.Primitives (entryTickName)
import Core.VectorRead (storeNames)
import Resource.Operands (Comparison (..), Operands (..), Row (..), operands)
import Frontend.Syntax (SExpr(..), STop(..))
import Safety (Measure (..), MeasureKind (..))
import Type.Syntax (Row (..), Type (..))

-- | The version of what a PROVEN bound means: the prices in this file and the
-- rules that judge them.  Raise it with any change that can make a bound stop
-- holding.  `fpr commit` records it with a version and checks an older one
-- again (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, D7).
--
--   1  every Int operation and every comparison one step (to 0.24)
--   2  an operation on an unbounded Int holds only while it stays small, and a
--      comparison is priced by what it compares
costModel :: Int
costModel = 2

data Cost
  = CN Integer -- a constant
  | CP Name -- a parameter's value (Int) in the function under analysis
  | CLen Name -- a parameter's length (structural descent)
  | CW Name -- the work of a function-valued parameter, applied once
  | CA Name -- the alloc of a function-valued parameter, applied once
  | CO String -- opaque w(name): unverified recursion, an undeclared primitive, or an unknown nonnegative cost/length
  | CK Name -- a named coefficient in a DECLARED bound, bound by a target manifest (omega in `omega * n`)
  | CAdd [Cost]
  | CMul [Cost]
  | CMax [Cost]
  | CMin [Cost] -- bounds that all hold: the smallest does
  | CNat Cost -- exact positive part: max(0, a possibly signed value)
  | CDivC Cost Integer -- ceiling division by a positive constant
  | CV String -- an opaque signed value; never a nonnegative resource atom
  deriving (Eq, Ord, Show)

-- work, alloc (bytes requested), live (bytes resident at the peak: under
-- the pool model everything allocated stays until a boundary, so live is
-- alloc except inside Sys.arena and a Sys.loop/loopWith step, which are torn
-- down), and for each persistent loop the body costs of ONE step
data CostEq = CostEq {ceWork :: Cost, ceAlloc :: Cost, ceLive :: Cost, ceSteps :: [(Cost, Cost, Cost)]} deriving (Eq, Show)

data Declared = Declared {dWork :: Maybe Cost, dAlloc :: Maybe Cost, dLive :: Maybe Cost, dSize :: Maybe Cost} deriving (Eq, Show)

--------------------------------------------------------------------------------
-- the algebra
--------------------------------------------------------------------------------

-- Bottom-up, each node once: the smart constructors below take children
-- that are ALREADY simplified and never call simp again.  (A first
-- version re-simplified subtrees at every level while distributing sums
-- into maxes, which was exponential in the nesting depth and did not
-- finish on examples/todo.fpr.)
simp :: Cost -> Cost
simp = \case
  CAdd xs -> mkAdd (map simp xs)
  CMul xs -> mkMul (map simp xs)
  CMax xs -> mkMax (map simp xs)
  CMin xs -> mkMin (map simp xs)
  CNat e -> mkNat (simp e)
  CDivC e k -> mkDiv (simp e) k
  c -> c

-- the size past which a function's cost equation is replaced by its opaque name
costLimit :: Int
costLimit = 4096

-- does the term have more than n nodes? Stops counting once it knows.
largerThan :: Int -> Cost -> Bool
largerThan n c = go [c] n < 0
  where
    go _ k | k < 0 = k
    go [] k = k
    go (x : rest) k = case x of
      CAdd xs -> go (xs ++ rest) (k - 1)
      CMul xs -> go (xs ++ rest) (k - 1)
      CMax xs -> go (xs ++ rest) (k - 1)
      CMin xs -> go (xs ++ rest) (k - 1)
      CNat y -> go (y : rest) (k - 1)
      CDivC y _ -> go (y : rest) (k - 1)
      _ -> go rest (k - 1)

simplifyCost :: Cost -> Cost
simplifyCost = simp

substituteCost :: M.Map Name Cost -> M.Map Name Cost -> Cost -> Cost
substituteCost values lengths = simp . substC values lengths M.empty M.empty

-- Transport a size bound between the parameter names of two representations.
-- Unavailable parameters stay opaque under the normal cost substitution.
rebindSizeBound :: [Name] -> [Name] -> Cost -> Maybe Cost
rebindSizeBound source target bound
  | length source /= length target = Nothing
  | otherwise = Just (substituteCost (M.fromList (zip source (map CP target)))
                         (M.fromList (zip source (map CLen target))) bound)

isN :: Cost -> Bool
isN CN {} = True
isN _ = False

mkAdd :: [Cost] -> Cost
mkAdd xs
  -- a max as the only non-constant term of a sum: push the constant into
  -- the arms, so nested max(a, max(b, c) + 2) + 2 flattens to one max.
  -- Only the sole-max case: distributing several maxes multiplies arms.
  | [CMax arms] <- rest0, k /= 0 = mkMax [mkAdd [arm, CN k] | arm <- arms]
  | otherwise = case (rest, k) of
      ([], _) -> CN k
      ([r], 0) -> r
      _ -> CAdd (rest ++ [CN k | k /= 0])
  where
    ys = concatMap unAdd xs
    k = sum [n | CN n <- ys]
    rest0 = filter (not . isN) ys
    -- like terms: 3 copies of w(strcat) print as 3·w(strcat)
    coef = \case
      CMul (CN c : t) -> (c, case t of [u] -> u; _ -> CMul t)
      y -> (1, y)
    -- Keep opposite-signed unknown-value terms in separate groups. Repeated
    -- terms with the same sign can stay compact without ever cancelling an
    -- unknown span. Only negative coefficients need the uncertainty scan.
    grouped = M.toList (M.fromListWith (+)
      [((b, c < 0 && not (null (signedUnknowns b))), c) | y <- rest0, let (c, b) = coef y])
    rest = [if c == 1 then b else CMul [CN c, b] | ((b, _), c) <- grouped, c /= 0]
    unAdd (CAdd ys') = ys'
    unAdd y = [y]

mkMul :: [Cost] -> Cost
mkMul xs
  | k == 0 = CN 0
  | otherwise = case (rest, k) of
      ([], _) -> CN k
      ([r], 1) -> r
      _ -> CMul ([CN k | k /= 1] ++ rest)
  where
    ys = concatMap unMul xs
    k = product [n | CN n <- ys]
    rest = filter (not . isN) ys
    unMul (CMul ys') = ys'
    unMul y = [y]

mkMax :: [Cost] -> Cost
mkMax xs = case rest ++ kmax of
  [] -> CN 0
  [r] -> r
  [e, CN 0] -> mkNat e
  zs -> CMax zs
  where
    -- sorted and distinct. A set, not `nub . sort`: nub compares every pair,
    -- and an arm is a tree (a large game's update made this minutes)
    ys0 = S.toAscList (S.fromList (concatMap unMax xs))
    ks = [n | CN n <- ys0]
    -- arms that differ only in their constant keep the largest one:
    -- max(x + 44, x + 45) is x + 45
    split = \case
      CAdd zs -> (sort [z | z <- zs, not (isN z)], sum [n | CN n <- zs])
      y -> ([y], 0)
    byBase = M.toList (M.fromListWith max [split y | y <- ys0, not (isN y)])
    rest = [case (b, k) of ([t], 0) -> t; _ -> CAdd (b ++ [CN k | k /= 0]) | (b, k) <- byBase]
    -- Parameter values (and opaque substituted arguments) can be signed.
    -- Discard a constant only when another arm has a proven lower bound.
    kmax = [CN (maximum ks) | not (null ks),
      not (any (maybe False (>= maximum ks) . lowerBound) rest)]
    unMax (CMax ys') = ys'
    unMax y = [y]

-- An opaque bound says nothing, so it goes as soon as another one is known.
mkMin :: [Cost] -> Cost
mkMin xs = case [CN k | k <- constant] ++ rest of
  [] -> CN 0
  [x] -> x
  arms -> CMin arms
  where
    arms0 = S.toAscList (S.fromList (concatMap unMin xs))
    known = case filter (not . hasOmega) arms0 of
      [] -> take 1 arms0
      closed -> closed
    constant = take 1 (sort [n | CN n <- known])
    rest = [x | x <- known, not (isN x), not (any (\k -> maybe False (>= k) (lowerBound x)) constant)]
    unMin (CMin ys) = ys
    unMin y = [y]

-- A lower bound independent of parameter values. Opaque costs/lengths are
-- nonnegative; opaque value arguments (CV) remain signed.
lowerBound :: Cost -> Maybe Integer
lowerBound = \case
  CN n -> Just n
  CLen _ -> Just 0
  CW _ -> Just 0
  CA _ -> Just 0
  CO _ -> Just 0
  CNat _ -> Just 0
  CAdd xs -> sum <$> mapM lowerBound xs
  CMul xs -> do
    ns <- mapM lowerBound xs
    if all (>= 0) ns then Just (product ns) else Nothing
  CMax xs -> case [n | Just n <- map lowerBound xs] of
    [] -> Nothing
    ns -> Just (maximum ns)
  CMin xs -> case mapM lowerBound xs of
    Just ns@(_ : _) -> Just (minimum ns)
    _ -> Nothing
  CDivC e k | k > 0 -> (\n -> (n + k - 1) `div` k) <$> lowerBound e
  _ -> Nothing

mkNat :: Cost -> Cost
mkNat (CN n) = CN (max 0 n)
mkNat e | maybe False (>= 0) (lowerBound e) = e
mkNat e = CNat e

mkDiv :: Cost -> Integer -> Cost
mkDiv _ k | k <= 0 = CO "invalid-resource-divisor"
mkDiv e k = case e of
  CN n -> CN ((n + k - 1) `div` k)
  _ -> if k == 1 then e else CDivC e k

hasOmega :: Cost -> Bool
hasOmega = \case
  CO _ -> True
  CV _ -> True
  CAdd xs -> any hasOmega xs
  CMul xs -> any hasOmega xs
  CMax xs -> any hasOmega xs
  CMin xs -> any hasOmega xs
  CNat e -> hasOmega e
  CDivC e _ -> hasOmega e
  _ -> False

omegas :: Cost -> [String]
omegas = nub . go
  where
    go = \case
      CO s -> [s]
      CV s -> [s]
      CAdd xs -> concatMap go xs
      CMul xs -> concatMap go xs
      CMax xs -> concatMap go xs
      CMin xs -> concatMap go xs
      CNat e -> go e
      CDivC e _ -> go e
      _ -> []

-- An opaque value is not an equality witness. Two unknown call arguments
-- may print the same placeholder but have different values: never cancel
-- their difference or use shared placeholder spelling in a bound proof.
signedUnknowns :: Cost -> [String]
signedUnknowns = \case
  CV s -> [s]
  CAdd xs -> concatMap signedUnknowns xs
  CMul xs -> concatMap signedUnknowns xs
  CMax xs -> concatMap signedUnknowns xs
  CMin xs -> concatMap signedUnknowns xs
  CNat e -> signedUnknowns e
  CDivC e _ -> signedUnknowns e
  _ -> []

-- substitute a callee's parameter symbols (value, length, work, alloc)
substC :: M.Map Name Cost -> M.Map Name Cost -> M.Map Name Cost -> M.Map Name Cost -> Cost -> Cost
substC vals lens works allocs = go
  where
    go = \case
      CP p -> M.findWithDefault (CV "?") p vals
      CLen p -> M.findWithDefault (CO "?") p lens
      CW p -> M.findWithDefault (CO "?") p works
      CA p -> M.findWithDefault (CO "?") p allocs
      CAdd xs -> CAdd (map go xs)
      CMul xs -> CMul (map go xs)
      CMax xs -> CMax (map go xs)
      CMin xs -> CMin (map go xs)
      CNat e -> CNat (go e)
      CDivC e k -> CDivC (go e) k
      c -> c

-- a cost whose own parameter symbols cannot be named from here (a
-- partner in a mutual group, or a function passed as a value and applied
-- to arguments we never see): every parameter symbol becomes `?`
opaqueParams :: Cost -> Cost
opaqueParams = substC M.empty M.empty M.empty M.empty

mentionsParams :: Cost -> Bool
mentionsParams = \case
  CP _ -> True
  CLen _ -> True
  CW _ -> True
  CA _ -> True
  CAdd xs -> any mentionsParams xs
  CMul xs -> any mentionsParams xs
  CMax xs -> any mentionsParams xs
  CMin xs -> any mentionsParams xs
  CNat e -> mentionsParams e
  CDivC e _ -> mentionsParams e
  _ -> False

prettyCost :: Cost -> String
prettyCost = pp . simp

pp :: Cost -> String
pp c = case c of
  CN n -> show n
  CP p -> p
  CLen p -> "len " ++ p
  CW p -> "work " ++ p
  CA p -> "alloc " ++ p
  CO s -> "ω(" ++ s ++ ")"
  CV s -> "ω(" ++ s ++ ")"
  CK k -> k
  CAdd xs -> intercalate " + " (map term xs)
  CMul xs -> intercalate "·" (map factor xs)
  CMax xs -> "max(" ++ intercalate ", " (map pp xs) ++ ")"
  CMin xs -> "min(" ++ intercalate ", " (map pp xs) ++ ")"
  CNat e -> "max(0, " ++ pp e ++ ")"
  CDivC e k -> "⌈" ++ pp e ++ "/" ++ show k ++ "⌉"
  where
    term x = case x of
      CN n | n < 0 -> "(" ++ show n ++ ")"
      _ -> pp x
    factor x = case x of
      CAdd _ -> "(" ++ pp x ++ ")"
      CN n | n < 0 -> "(" ++ show n ++ ")"
      _ -> pp x

--------------------------------------------------------------------------------
-- the pass
--------------------------------------------------------------------------------

-- primitives with a declared cost, given the LENGTHS of their arguments:
-- (work, alloc bytes).  Read off runtime/runtime.c: a string carries its
-- length (strlen, charAt are O(1)); strcat copies both and asks for
-- 16 + len a + len b (sizeof str_t + bytes); substr is bounded by its
-- source.  Anything applied that is neither a program global, a local,
-- nor here is w(name): `str` renders any value, `print` is I/O.
-- | Does a call to this primitive allocate?  Nothing: not a primitive the cost
-- pass knows (a call into unknown code, assumed to allocate by ReceiveTurns'
-- self-tail-call boundaries).  Just False: a primitive whose alloc is zero
-- whatever its arguments (arithmetic, comparisons, projections).
primAllocates :: Name -> Int -> Maybe Bool
primAllocates n arity = case primCostOf n (replicate arity (CO "?")) of
  Nothing -> Nothing
  Just (_, a) -> Just (simp a /= CN 0)

-- | A function's allocation is not a constant the pass can name: it grows
-- with a parameter, or the pass cannot see it (opaque).  The call-region
-- rule (docs/2026-10-25-REGIONS-LOOPS-CALLS.md) wraps such calls; a constant
-- allocation never fills the slab a region needs before it opens.
allocGrows :: (String -> Bool) -> CostEq -> Bool
allocGrows growing (CostEq _ a _ _) = let a' = simp a in mentionsParams a' || any growing (omegas a')

primCostOf :: Name -> [Cost] -> Maybe (Cost, Cost)
primCostOf g lens
  | g == entryTickName, [_] <- lens = unit -- entry scheduling work, no actor allocation
  | g `elem` ["+", "-", "*", "/", "%", "<", "<=", ">", ">=", "==", "!=", "and", "or", "not", "and2", "or2", "neg"] = unit
  | g `elem` ["I32." ++ w | w <- ["+", "-", "*", "/", "mod", "quot", "rem", "divU", "remU", "<", ">", "<=", ">=", "==", "!=", "ltU", "gtU", "leU", "geU", "and", "or", "xor", "not", "neg", "shl", "shrU", "shr", "rotl", "rotr", "setBit", "clearBit", "testBit", "mask", "clz", "ctz", "popcnt", "truncN"]] = unit
  | g `elem` ["I64." ++ w | w <- ["+", "-", "*", "/", "mod", "quot", "rem", "divU", "remU", "<", ">", "<=", ">=", "==", "!=", "ltU", "gtU", "leU", "geU", "and", "or", "xor", "not", "neg", "shl", "shrU", "shr", "rotl", "rotr", "setBit", "clearBit", "testBit", "mask", "clz", "ctz", "popcnt", "truncN", "toInt"]] = unit
  | g `elem` ["error", "drop"] = unit
  | g == "keep" = Just (CN 0, CN 0)
  | g `elem` ["Int.toField", "Int.ofField"] = Just (CN 0, CN 0) -- a raw field's word is the integer: a move
  | g `elem` ["String.len", "String.at"] = unit
  | g == "String.fromCode" = Just (CN 1, CN 17)
  -- a trie node by field number (std/map; runtime.c g_nodeGet): a read
  -- and a store are a word; nodeWith copies a sixteen-field cell
  | g `elem` ["nodeGet", "nodeSet"] = unit
  | g == "nodeWith" = Just (CN 18, CN 152)
  | g == "String.cat", [a, b] <- lens = Just (CAdd [CN 1, a, b], CAdd [CN 16, a, b])
  | g == "String.sub", (a : _) <- lens = Just (CAdd [CN 1, a], CAdd [CN 16, a])
  | g == "parseInt", [a] <- lens = Just (CAdd [CN 1, a], CN 0)
  -- std/string's byte scans (runtime.c): one pass over at most the String's
  -- bytes, nothing allocated
  | g `elem` ["strFindByte", "strFindSpace", "strDigits"], (a : _) <- lens = Just (CAdd [CN 1, a], CN 0)
  | otherwise = Nothing
  where
    unit = Just (CN 1, CN 0)

-- | Whose prices a query reads. The region planner's decide where regions go,
-- so a new price there changes generated code. The report's only change what is
-- printed and which declared bounds hold: they add to the planner's.
data Prices
  = ForPlacement
  -- with what a number takes on the target, and the parameters of each
  -- function that are Ints: as the key of a hash table, one is a single step long
  | ForReport Numbers (M.Map Name (S.Set Name))
  deriving (Eq, Show)

-- | The bytes a number's own cell asks for, by type (runtime/numeric.inc and
-- fpr.h): none where the value is the word itself.
data Numbers = Numbers {i64Cell, i32Cell, f64Cell, f32Cell :: Integer} deriving (Eq, Show)

-- | On a word of so many bytes; `raw` is the ABI of a Builtin image, which
-- keeps an integer that fits the word in it. An I32 of a 32-bit target takes a
-- cell only outside the tagged range, so its price is a bound.
numbersOn :: Int -> Bool -> Numbers
numbersOn wordBytes raw
  | wordBytes == 8 = Numbers {i64Cell = if raw then 0 else 24, i32Cell = 0, f64Cell = 0, f32Cell = 0}
  | otherwise = Numbers {i64Cell = 24, i32Cell = if raw then 0 else 16, f64Cell = 24, f32Cell = 16}

-- the costing environment's slot for "the pair a MapLin read answered, over
-- this parameter's map" (not a source name: '#' cannot start one)
mapLinReadKey :: Name -> Name
mapLinReadKey t = '#' : t

-- the report's slots for the length of a let-bound value, and of the vector in
-- the pair a read answered. A length may be an upper bound; where it is exact
-- the same number stands in the last slot too.
lengthKey, pairKey, exactKey :: Name -> Name
lengthKey x = "#len:" ++ x
pairKey x = "#pair:" ++ x
exactKey x = "#exact:" ++ x

-- the cell a constructor with n fields asks the allocator for (runtime/fpr.h)
cellBytes :: Int -> Integer
cellBytes 0 = 0 -- nullary constructors are statics (fpr_true, fpr_false, fpr_unit, Nil)
cellBytes n = 8 + 8 * fromIntegral n

-- | Every function's equations, in its own Core parameter names, plus the
-- surface names to print them with (first clause's plain variables).
costProgram ::
  M.Map Name Measure -> -- Safety's verified measures, by (qualified) function name
  M.Map Name Declared -> -- declared bounds over Core parameter names
  Prog ->
  M.Map Name (CostEq, CostEq) -- (derived, effective): callers see the DECLARED bound where there is one
costProgram measures declared prog = costProgramFor (M.keysSet prog) measures declared prog

-- Derive only requested contracts and their transitive dependencies. In
-- particular, importing a bounded library helper must not force equations
-- for an application's unrelated, potentially enormous rendering graph.
costProgramFor :: S.Set Name -> M.Map Name Measure -> M.Map Name Declared -> Prog -> M.Map Name (CostEq, CostEq)
costProgramFor = costProgramForWithSizes M.empty

-- Result sizes enter only through a separately verified fact table. Source
-- annotations alone are never evidence for a caller's resource equation.
costProgramForWithSizes :: M.Map Name Cost -> S.Set Name -> M.Map Name Measure -> M.Map Name Declared -> Prog -> M.Map Name (CostEq, CostEq)
costProgramForWithSizes verifiedSizes roots measures declared prog =
  fst (costQueries ForPlacement verifiedSizes roots measures declared prog)

-- The first query is closed over its dependencies. A subsequent report may
-- request other roots and reuse every solved component of the first query.
-- Keep the extra traversal lazy so an editor timeout cannot affect admission.
costQueries :: Prices -> M.Map Name Cost -> S.Set Name -> M.Map Name Measure -> M.Map Name Declared -> Prog ->
  (M.Map Name (CostEq,CostEq), S.Set Name -> M.Map Name (CostEq,CostEq))
costQueries prices verifiedSizes roots measures declared prog = (report initial, additional)
  where
    globals = M.keysSet prog
    ctx = CostCtx prices verifiedSizes measures declared prog globals
      (case prices of ForReport _ _ -> stoppingFunctions prog; ForPlacement -> S.empty)
    report = M.mapWithKey (\n e -> (e, effectiveEq declared n e))
    dependencies = Lazy.map (\(ps, body) -> S.toList
      (definitionReferences (ps, body) `S.intersection` globals)) prog
    reachable = reachableFrom (dependencies M.!) S.empty . S.toList . S.intersection globals
    initial = solve M.empty (reachable roots)
    additional requested =
      let selected = reachable requested
          missing = selected `S.difference` M.keysSet initial
       in report (M.restrictKeys (solve initial missing) selected)
    solve known names = foldl step known (stronglyConnComp
      [(n, n, dependencies M.! n) | n <- S.toList names])
    step done (AcyclicSCC n) = M.insert n (costPlain ctx done S.empty n) done
    step done (CyclicSCC ns) = costRecursiveGroup ctx done ns

-- Monotonicity in all structural lengths. Signed scalar factors need a
-- nonnegative proof before multiplying a size-dependent expression.
monotoneLengths :: Cost -> Bool
monotoneLengths c | not (hasLength c) = True
monotoneLengths c = case c of
  CLen _ -> True
  CAdd xs -> all monotoneLengths xs
  CMax xs -> all monotoneLengths xs
  CMin xs -> all monotoneLengths xs
  CNat e -> monotoneLengths e
  CDivC e k -> k > 0 && monotoneLengths e
  CMul xs -> all monotoneLengths xs && all (maybe False (>=0) . lowerBound) xs
  _ -> False

hasLength :: Cost -> Bool
hasLength = \case
  CLen _ -> True
  CAdd xs -> any hasLength xs
  CMul xs -> any hasLength xs
  CMax xs -> any hasLength xs
  CMin xs -> any hasLength xs
  CNat e -> hasLength e
  CDivC e _ -> hasLength e
  _ -> False

-- the four results of costing an expression
data R = R Cost Cost Cost [(Cost, Cost, Cost)]

-- | A cost of function n in n's surface parameter names.
inSourceNames :: M.Map Name [Name] -> Prog -> Name -> Cost -> Cost
inSourceNames surface prog n = renameC (\p -> let (root, path) = break (== '.') p in M.findWithDefault root root ren ++ path)
  where ren = M.fromList (zip (maybe [] fst (M.lookup n prog)) (M.findWithDefault [] n surface))

-- | The fields of these parameters by their names, where a parameter is a
-- record: the lowered program has them by position, in the order of the names.
nameFields :: M.Map Name Type -> Cost -> Cost
nameFields types = renameC (\p -> let (root, path) = break (== '.') p in root ++ maybe path (fields path) (M.lookup root types))
  where
    fields path ty = case path of
      '.' : '#' : rest | (i@(_ : _), more) <- span isDigit rest -> case ty of
        TRec row | (f, t) : _ <- drop (read i) (closed row) -> '.' : f ++ fields more t
        TTupT ts | t : _ <- drop (read i) ts -> ".#" ++ i ++ fields more t
        _ -> path
      _ -> path
    -- an open row does not say what else is in the record, so not the places
    closed row = maybe [] (sortOn fst) (go row)
    go = \case
      RNil -> Just []
      RExt f t rest -> ((f, t) :) <$> go rest
      RV _ -> Nothing

renameC :: (Name -> Name) -> Cost -> Cost
renameC r = go
  where
    go = \case
      CP p -> CP (r p)
      CLen p -> CLen (r p)
      CW p -> CW (r p)
      CA p -> CA (r p)
      CAdd xs -> CAdd (map go xs)
      CMul xs -> CMul (map go xs)
      CMax xs -> CMax (map go xs)
      CMin xs -> CMin (map go xs)
      CNat e -> CNat (go e)
      CDivC e k -> CDivC (go e) k
      c -> c

-- | The report for a set of functions: equations in the source's words
-- (`sourced`), with the opaque terms each depends on and what `noteOf` it
-- they assume.
renderReport :: (Name -> Cost -> Cost) -> (Name -> [String]) -> M.Map Name CostEq -> S.Set Name -> [Name] -> [String]
renderReport sourced noteOf eqs liveDeclared names =
  concat
    [ [ pad n ++ "  work  <= " ++ prettyCost (rename w),
        pad "" ++ "  alloc <= " ++ prettyCost (rename a) ++ " bytes"
      ]
        ++ [pad "" ++ "  live  <= " ++ prettyCost (rename l) ++ " bytes" | simp l /= simp a || S.member n liveDeclared]
        ++ [pad "" ++ "  per scoped step: work <= " ++ prettyCost (rename sw) ++ ", alloc <= " ++ prettyCost (rename sa) ++ " bytes" | (sw, sa, _) <- steps]
        ++ [pad "" ++ "  opaque: " ++ intercalate ", " os | let os = nub (omegas w ++ omegas a ++ omegas l), not (null os)]
        ++ [pad "" ++ "  " ++ note | note <- noteOf n]
      | n <- names,
        Just (CostEq w a l steps) <- [M.lookup n eqs],
        let rename = sourced n
    ]
  where
    width = maximum (8 : map length names)
    pad s = "  " ++ s ++ replicate (width - length s) ' '

--------------------------------------------------------------------------------
-- declared bounds (stage 2)
--------------------------------------------------------------------------------

-- | The bounds written in signatures, as costs over the function's CORE
-- parameter names (surface names matched by position with the first
-- clause), plus the errors for anything a bound may not say.
declaredBounds :: S.Set Name -> M.Map Name [Name] -> Prog -> [STop] -> (M.Map Name Declared, [String])
declaredBounds coefs surface prog tops = (M.fromList [(n, b) | (n, Right b) <- converted], concat [es | (_, Left es) <- converted])
  where
    sigs = [(n, [(k, e) | Just (k, e) <- pres, k `elem` ["$work", "$alloc", "$live", "$size"]]) | TSig n _ pres <- tops]
    converted = [(n, convert n bs) | (n, bs) <- sigs, not (null bs)]
    convert n bs = case M.lookup n prog of
      Nothing -> Left [n ++ ": a resource bound on a signature with no definition is not supported yet (declare the primitive's cost in the compiler's table)"]
      Just (ps, _) ->
        let ren = M.fromList (zip (M.findWithDefault [] n surface) ps)
            one (k, e) = (,) k <$> toCost coefs n ren e
            rs = map one bs
            errs = concat [es | Left es <- rs]
            oks = [(k, c) | Right (k, c) <- rs]
            pick k = case [c | (k', c) <- oks, k' == k] of
              [] -> Nothing
              cs -> Just (simp (CMax cs)) -- several bounds of one kind: the tightest wins only if all hold; keep the max, the check below sees each
         in if null errs then Right (Declared (pick "$work") (pick "$alloc") (pick "$live") (pick "$size")) else Left errs

-- the bound language: integer literals, parameters, `len p`, `work p`,
-- `alloc p` of a function-valued parameter, +, * and max
toCost :: S.Set Name -> Name -> M.Map Name Name -> SExpr -> Either [String] Cost
toCost coefs fn ren = go
  where
    param v = case M.lookup v ren of
      Just p -> Right p
      Nothing -> Left [fn ++ ": the bound names `" ++ v ++ "`, which is not a parameter of " ++ fn ++ (if S.null coefs then " -- a named coefficient needs a target manifest (--manifest=FILE with `coefficient " ++ v ++ " <n>`)" else " nor a coefficient of the manifest (" ++ intercalate ", " (S.toList coefs) ++ ")")]
    go = \case
      SMark _ e -> go e
      SInt k -> Right (CN k)
      SVar v
        | M.member v ren -> CP <$> param v
        | S.member v coefs -> Right (CK v)
        | otherwise -> CP <$> param v
      SApp (SVar "len") (SVar v) -> CLen <$> param v
      SApp (SVar "len") (SProj (SVar v) _) -> Left [fn ++ ": `len " ++ v ++ ".field` -- the size of a record field is not yet nameable in a bound (the pass knows the field by position); bound the length as a parameter instead"]
      SApp (SVar "work") (SVar v) -> CW <$> param v
      SApp (SVar "alloc") (SVar v) -> CA <$> param v
      SBin "+" a b -> (\x y -> CAdd [x, y]) <$> go a <*> go b
      SBin "-" a b -> (\x y -> CAdd [x, CMul [CN (-1), y]]) <$> go a <*> go b
      SUnary "-" a -> (\x -> CMul [CN (-1), x]) <$> go a
      SBin "*" a b -> (\x y -> CMul [x, y]) <$> go a <*> go b
      SApp (SApp (SVar "max") a) b -> (\x y -> CMax [x, y]) <$> go a <*> go b
      e -> Left [fn ++ ": the bound uses `" ++ take 40 (show e) ++ "`; a bound is built from integers, parameters, len p, work p, alloc p, +, -, * and max"]

data Verdict
  = Proven
  | Conditional [String] -- proven of a run in which these operations meet only small Ints (Resource.SmallInt)
  | Over String -- the monomial whose derived coefficient exceeds the declared one
  | Unproved [String] -- the opaque terms the derived cost depends on
  deriving (Eq, Show)

-- | A proof that rests on the named Int operations staying small.
assuming :: [String] -> Verdict -> Verdict
assuming (o : os) Proven = Conditional (o : os)
assuming _ v = v

-- | Integer values are signed unless an enforced input precondition proves
-- otherwise. Lengths and callback resource costs are naturally nonnegative.
-- Compare the exact polynomial difference, including terms present only on
-- the declared side. Max/ceil atoms are expanded with the polarity of their
-- coefficient; an upper envelope is never mistaken for a declared budget.
checkBounds :: Cost -> Cost -> Verdict
checkBounds = checkBoundsWith id

checkBoundsWith :: (Cost -> Cost) -> Cost -> Cost -> Verdict
checkBoundsWith = checkBoundsUnderWith S.empty

checkBoundsUnderWith :: S.Set Name -> (Cost -> Cost) -> Cost -> Cost -> Verdict
checkBoundsUnderWith nonnegative = checkBoundsGiven nonnegative []

-- Each supplied expression is nonnegative on the current successful path.
-- Callers must derive these facts from checked guards/patterns, not budgets.
checkBoundsAssuming :: [Cost] -> Cost -> Cost -> Verdict
checkBoundsAssuming facts = checkBoundsGiven S.empty facts id

checkBoundsGiven :: S.Set Name -> [Cost] -> (Cost -> Cost) -> Cost -> Cost -> Verdict
checkBoundsGiven nonnegative facts rename derived declared
  | not (null signedUnknown) = Unproved (map ("unknown signed value: " ++) signedUnknown)
  | not (null unknown) = Unproved unknown
  | prove difference = Proven
  | any (not . naturalMonomial . fst) (M.toList difference) =
      Unproved ["signed input domain or unsupported resource inequality"]
  | otherwise = case [(m, d, M.findWithDefault 0 m declP) | (m,d) <- M.toList derivedP,
                       d > M.findWithDefault 0 m declP] ++
                     [(m,0,c) | (m,c) <- M.toList declP, c < 0, M.notMember m derivedP] of
      (m,d,c):_ -> Over (monomial m ++ ": derived " ++ showR d ++ ", declared " ++ showR c)
      [] -> Unproved ["unsupported resource inequality"]
  where
    signedUnknown = nub (signedUnknowns (simp derived) ++ signedUnknowns (simp declared))
    unknown = [o | o <- omegas (simp derived), o `notElem` omegas (simp declared)]
    derivedP = polyOf (simp derived)
    declP = polyOf (simp declared)
    difference = clean (M.unionWith (+) declP (M.map negate derivedP))
    clean = M.filter (/= 0)
    -- Signed atoms may be squared, but an odd power needs a domain proof.
    naturalMonomial as = all (\(a,n) -> even n || naturalAtom a)
      (M.toList (M.fromListWith (+) [(a,1 :: Int) | a <- as]))
    naturalAtom = \case
      CP n -> S.member n nonnegative
      CLen _ -> True
      CW _ -> True
      CA _ -> True
      CO _ -> True
      CNat _ -> True
      CMax xs -> any (positive . polyOf) xs
      CMin xs -> all (positive . polyOf) xs
      CDivC e k -> k > 0 && positive (polyOf e)
      _ -> False
    basicPositive p = all (\(m,c) -> c >= 0 && naturalMonomial m) (M.toList (clean p))
    -- A positive multiple of a path fact plus an independently nonnegative
    -- polynomial is a concrete witness. This deliberately is not a general
    -- nonlinear solver. Restrict facts to linear signed values/lengths so
    -- naturalAtom never recursively re-enters an assumed max/ceil expression.
    factPolys = [p | f <- facts, let p = clean (polyOf (simp f)), all simple (M.keys p)]
    simple [] = True
    simple [CP _] = True
    simple [CLen _] = True
    simple _ = False
    positive p = basicPositive p || or
      [basicPositive (M.unionWith (+) p (M.map (negate . (* scale)) fact))
       | fact <- factPolys,
         scale <- nub (1 : [a/b | (m,b) <- M.toList fact, b /= 0,
                           Just a <- [M.lookup m p], a/b > 0])]
    prove p0
      | positive p = True
      -- what must hold in every case first: a choice may depend on it
      | otherwise = case filter fst expansions ++ filter (not . fst) expansions of
          [] -> False
          (every, candidates):_ -> (if every then all else any) prove candidates
      where
        p = clean p0
        -- Removing an atom is sound only when its remaining multiplier is
        -- nonnegative. A signed multiplier keeps the exact opaque algebraic
        -- atom and causes a conservative refusal, never a sign guess.
        expansions =
          [((c < 0) /= smallest atom, [clean (M.unionWith (+) (M.delete m p)
                  (mulP (M.singleton rest c) replacement)) | replacement <- replacements c atom])
           | (m,c) <- M.toList p,
             (atom,rest) <- picks m, naturalMonomial rest,
             not (null (replacements c atom))]
    smallest = \case CMin _ -> True; _ -> False
    picks [] = []
    picks (x:xs) = (x,xs) : [(y,x:ys) | (y,ys) <- picks xs]
    replacements c = \case
      CNat e -> map polyOf [CN 0,e]
      CMax xs -> map polyOf xs
      CMin xs -> map polyOf xs
      CDivC e k | k > 0 ->
        [M.insertWith (+) [] (if c < 0 then 1 else 0)
          (M.map (/ fromIntegral k) (polyOf e))]
      _ -> []
    monomial [] = "constant"
    monomial as = intercalate "·" (map (pp . renameAtom) as)
    renameAtom = \case
      CNat e -> CNat (renameAtom e)
      CMax xs -> CMax (map renameAtom xs)
      CMin xs -> CMin (map renameAtom xs)
      CAdd xs -> CAdd (map renameAtom xs)
      CMul xs -> CMul (map renameAtom xs)
      CDivC e k -> CDivC (renameAtom e) k
      c -> rename c
    showR r = if denominator r == 1 then show (numerator r) else show (numerator r) ++ "/" ++ show (denominator r)

-- Exact polynomial algebra: max and ceil retain their identity until the
-- inequality proof knows the sign of the multiplier and the required bound.
type Poly = M.Map [Cost] Rational

polyOf :: Cost -> Poly
polyOf = \case
  CN n -> M.singleton [] (fromIntegral n)
  CAdd xs -> M.unionsWith (+) (map polyOf xs)
  CMul xs -> foldr mulP (M.singleton [] 1) (map polyOf xs)
  atom -> M.singleton [atom] 1

mulP :: Poly -> Poly -> Poly
mulP a b = M.fromListWith (+) [(sort (ma ++ mb), ca * cb) | (ma, ca) <- M.toList a, (mb, cb) <- M.toList b]

renderVerdict :: Verdict -> String
renderVerdict = \case
  Proven -> "PROVEN"
  Conditional os -> "CONDITIONAL (holds while every Int stays small; unbounded Int: " ++ intercalate ", " os ++ ")"
  Over m -> "OVER (" ++ m ++ ")"
  Unproved os -> "UNPROVED (opaque: " ++ intercalate ", " os ++ ")"

-- | A declared bound's named coefficients, bound by the manifest.
substCoefs :: M.Map Name Integer -> Cost -> Cost
substCoefs ks = go
  where
    go = \case
      CK k | Just n <- M.lookup k ks -> CN n
      CAdd xs -> CAdd (map go xs)
      CMul xs -> CMul (map go xs)
      CMax xs -> CMax (map go xs)
      CMin xs -> CMin (map go xs)
      CNat e -> CNat (go e)
      CDivC e k -> CDivC (go e) k
      c -> c

coefsIn :: Cost -> [Name]
coefsIn = nub . go
  where
    go = \case
      CK k -> [k]
      CAdd xs -> concatMap go xs
      CMul xs -> concatMap go xs
      CMax xs -> concatMap go xs
      CMin xs -> concatMap go xs
      CNat e -> go e
      CDivC e _ -> go e
      _ -> []

-- | Opaque primitives the manifest prices: w(print) becomes a number.
resolvePrims :: (Name -> Maybe Integer) -> Cost -> Cost
resolvePrims price = go
  where
    go = \case
      CO g | Just n <- price g -> CN n
      CAdd xs -> CAdd (map go xs)
      CMul xs -> CMul (map go xs)
      CMax xs -> CMax (map go xs)
      CMin xs -> CMin (map go xs)
      CNat e -> CNat (go e)
      CDivC e k -> CDivC (go e) k
      c -> c

-- | A cost with no parameters, sizes or opaque terms left: the number.
evalConst :: Cost -> Maybe Integer
evalConst c = case simp c of
  CN n -> Just n
  _ -> Nothing

-- Helpers

-- What costing reads. `ccVerifiedSizes` holds proven result bounds, over the
-- corresponding Core parameter names.
data CostCtx = CostCtx
  { ccPrices :: Prices,
    ccVerifiedSizes :: M.Map Name Cost,
    ccMeasures :: M.Map Name Measure,
    ccDeclared :: M.Map Name Declared,
    ccProg :: Prog,
    ccGlobals :: S.Set Name,
    ccStopping :: S.Set Name -- functions no call of which returns; the report's
  }

-- what a CALLER substitutes for a function: its declaration if it has one
effectiveEq :: M.Map Name Declared -> Name -> CostEq -> CostEq
effectiveEq declared n e@(CostEq w a l _) = case M.lookup n declared of
  Just d -> e {ceWork = fromMaybe w (dWork d), ceAlloc = fromMaybe a (dAlloc d), ceLive = fromMaybe l (dLive d)}
  Nothing -> e

opaqueEq :: Name -> CostEq
opaqueEq n = CostEq (CO n) (CO n) (CO n) []

-- A caller substitutes its callees' equations whole, so a term grows with
-- the depth of the call graph under it: a large program's top functions
-- reached millions of nodes and the simplifier (which sorts a max's arms,
-- comparing trees) took minutes. Past `costLimit` nodes an equation says
-- nothing a reader or a region decision uses; the function is then
-- opaque, as an unmeasured recursion is: never an understatement.
-- each component on its own, and only when something asks for it: most
-- equations are never read whole (the region analysis reads allocation)
boundedEq :: Name -> CostEq -> CostEq
boundedEq n (CostEq w a l steps) = CostEq (cap w) (cap a) (cap l) steps
  where
    cap c = if largerThan costLimit c then CO n else c

-- a function whose calls into `grp` cost one unit (costRecursiveGroup applies
-- the call-count factor)
costPlain :: CostCtx -> M.Map Name CostEq -> S.Set Name -> Name -> CostEq
costPlain ctx done grp n =
  let (ps, body) = ccProg ctx M.! n
      sub = parameters ctx n ps
      R w a l steps = costExpr ctx done grp (M.fromList [(p, p) | p <- ps]) sub body
   in boundedEq n (CostEq (simp w) (simp a) (simp l) [(simp x, simp y, simp z) | (x, y, z) <- steps])

costRecursiveGroup :: CostCtx -> M.Map Name CostEq -> [Name] -> M.Map Name CostEq
costRecursiveGroup ctx done ns =
  case mapM (\n -> (,) n <$> measureFor ctx n) ns of
    Just ms | all (linearCalls (ccProg ctx) (S.fromList ns) . (ccProg ctx M.!)) ns ->
      let grp = S.fromList ns
          bodies = M.fromList [(n, costPlain ctx done grp n) | n <- ns]
          stable = M.fromList [(n, stableArgs grp n (ccProg ctx M.! n)) | n <- ns]
          perCall n =
            let CostEq w a l _ = bodies M.! n
                partners = [bodies M.! g | g <- ns, g /= n]
                bounded = stableCost (stable M.! n)
             in ( CMax (bounded w : [opaqueParams (ceWork b) | b <- partners]),
                  CMax (bounded a : [opaqueParams (ceAlloc b) | b <- partners]),
                  CMax (bounded l : [opaqueParams (ceLive b) | b <- partners])
                )
          eqFor (n, (mc, step)) =
            let edges = CDivC (CNat mc) step
                calls = CAdd [edges, CN 1]
                (w, a, l) = perCall n
                whole = (simp (CMul [calls, w]), simp (CMul [calls, a]), simp (CMul [calls, l]))
                -- a varying parameter left the per-call bound opaque; try
                -- charging the exit path once, at its final arguments
                (w', a', l') = case ns of
                  [_] | any isVarying (triple whole),
                        split : _ <- [s | lengths <- False : [True | reporting ctx],
                                          let s = exitSplit lengths ctx done grp n edges, not (any isVarying (triple s))] -> split
                  _ -> whole
             in (n, boundedEq n (CostEq w' a' l' (ceSteps (bodies M.! n))))
          triple (x, y, z) = [x, y, z]
       in foldr (\(n, e) acc -> M.insert n e acc) done (map eqFor ms)
    _ ->
      let grp = S.fromList ns
          -- Unmeasured or branching recursion: the call count is unknown, so work is opaque,
          -- but a group none of whose bodies allocates per call allocates
          -- nothing however often it runs (a list walk, a search)
          allocFree = all (\n -> simp (ceAlloc (costPlain ctx done grp n)) == CN 0) ns
          eqOf n = if allocFree then CostEq (CO n) (CN 0) (CO n) [] else opaqueEq n
       in foldr (\n acc -> M.insert n (eqOf n) acc) done ns

varyingTag :: String
varyingTag = "varying-recursive-parameter:"

-- A decreasing measure does not bound other arguments: an accumulator
-- can double at each step. Preserve a parameter-dependent per-call cost
-- only when that parameter is forwarded unchanged on every recursive
-- edge. A later solver may prove useful monotone bounds; guessing the
-- initial argument here would understate both work and live allocation.
stableCost :: S.Set Name -> Cost -> Cost
stableCost = stableCostWith M.empty

-- `grown`: a varying parameter's length, replaced by its bound at the
-- final call (see exitSplit)
stableCostWith :: M.Map Name Cost -> S.Set Name -> Cost -> Cost
stableCostWith grown stable = walk
  where
    keep p atom = if any (\q -> p == q || (q ++ ".#") `isPrefixOf` p) (S.toList stable)
      then atom else (case atom of CP _ -> CV; _ -> CO) (varyingTag ++ p)
    walk = \case
      c@(CP p) -> keep p c
      CLen p | Just g <- M.lookup p grown -> g
      c@(CLen p) -> keep p c
      c@(CW p) -> keep p c
      c@(CA p) -> keep p c
      CAdd xs -> CAdd (map walk xs)
      CMul xs -> CMul (map walk xs)
      CMax xs -> CMax (map walk xs)
      CMin xs -> CMin (map walk xs)
      CNat e -> CNat (walk e)
      CDivC e k -> CDivC (walk e) k
      c -> c

isVarying :: Cost -> Bool
isVarying = \case
  CO t -> varyingTag `isPrefixOf` t
  CV t -> varyingTag `isPrefixOf` t
  CAdd xs -> any isVarying xs
  CMul xs -> any isVarying xs
  CMax xs -> any isVarying xs
  CMin xs -> any isVarying xs
  CNat e -> isVarying e
  CDivC e _ -> isVarying e
  _ -> False

-- A linear measured recursion is a chain of calls: every call but the
-- last takes a path that makes the recursive call, and the last takes
-- one that does not. So a chain of at most calls = edges + 1 calls
-- costs at most
--   edges * (the recursive paths, over stable parameters)
--   + (the exit paths, once, at the final arguments).
-- An accumulator that every recursive edge passes on unchanged or with
-- at most k cells consed in front ends with length <= its entry length
-- + k * edges, where edges = calls - 1 = the measure's step count. This
-- is what lets `mapGo f xs acc = ... Nil -> reverse acc` charge its
-- final reverse once instead of an opaque amount on every call. Other
-- varying parameters stay opaque, and the caller keeps the plain bound
-- unless the split removes every varying term.
--
-- With `lengths`, which only the report asks for, the recursive paths may
-- depend on such a parameter's length too: no call sees a longer one than the
-- last, so each is charged for that. A `Vector.set` loop copies the whole
-- vector every time round, and this is what gives its total a name.
exitSplit :: Bool -> CostCtx -> M.Map Name CostEq -> S.Set Name -> Name -> Cost -> (Cost, Cost, Cost)
exitSplit lengths ctx done grp n edges =
  let (ps, body) = ccProg ctx M.! n
      sub = parameters ctx n ps
      costOf b = let R w a l _ = costExpr ctx done grp (M.fromList [(p, p) | p <- ps]) sub b in (w, a, l)
      stable = stableArgs grp n (ps, body)
      grown = M.fromList [ (p, CAdd [CLen p, CMul [CN k, edges]])
                         | (p, k) <- M.toList (lengthGrowth ctx grp n (ps, body)), S.notMember p stable ]
      (rw, ra, rl) = costOf (recPaths grp S.empty body)
      (bw, ba, bl) = costOf (exitPaths grp S.empty body)
      onRec r | lengths, monotoneLengths (simp r) = onExit r
              | otherwise = stableCost stable r
      onExit = stableCostWith grown stable
      total r b = simp (CAdd [CMul [edges, onRec r], onExit b])
   in (total rw bw, total ra ba, total rl bl)

callsGroup :: S.Set Name -> S.Set Name -> Core -> Bool
callsGroup grp = go
  where
    go bound = \case
      CVar v -> S.member v grp && S.notMember v bound
      CApp a b -> go bound a || go bound b
      CLam xs b -> go (bound <> S.fromList xs) b
      CLet x a b -> go bound a || go (S.insert x bound) b
      CIf c t f -> any (go bound) [c, t, f]
      CMk _ _ fs -> any (go bound) fs
      CTagEq _ _ x -> go bound x
      CProj _ x -> go bound x
      _ -> False

-- only the paths that make a group call (a path that does not becomes a
-- dead arm); the split stays at branches and lets whose own condition or
-- bound value makes no call, and keeps everything else whole
recPaths :: S.Set Name -> S.Set Name -> Core -> Core
recPaths grp bound e
  | not (callsGroup grp bound e) = CErr "exit path"
  | CIf c t f <- e, not (callsGroup grp bound c) = CIf c (recPaths grp bound t) (recPaths grp bound f)
  | CLet x a b <- e, not (callsGroup grp bound a) = CLet x a (recPaths grp (S.insert x bound) b)
  | otherwise = e

-- only the paths that make no group call: an expression every path of
-- which makes one becomes a dead arm, and anything unsure stays whole
exitPaths :: S.Set Name -> S.Set Name -> Core -> Core
exitPaths grp bound e
  | not (callsGroup grp bound e) = e
  | mustCall grp bound e = CErr "recursive path"
  | CIf c t f <- e, not (callsGroup grp bound c) = CIf c (exitPaths grp bound t) (exitPaths grp bound f)
  | CLet x a b <- e, not (callsGroup grp bound a) = CLet x a (exitPaths grp (S.insert x bound) b)
  | otherwise = e

-- every evaluation of the expression makes a group call (strict
-- positions only; a lambda body need not run)
mustCall :: S.Set Name -> S.Set Name -> Core -> Bool
mustCall grp = go
  where
    go bound = \case
      app@CApp {} ->
        let (h, args) = spineOf app
         in case h of
              CVar g | S.member g grp && S.notMember g bound -> True
              _ -> any (go bound) (h : args)
      CLet x a b -> go bound a || go (S.insert x bound) b
      CIf c t f -> go bound c || (go bound t && go bound f)
      CMk _ _ fs -> any (go bound) fs
      CTagEq _ _ x -> go bound x
      CProj _ x -> go bound x
      _ -> False

-- per parameter, the most list cells any self-call conses in front of
-- it (0: forwarded unchanged); absent when some self-call passes anything
-- else in its position, or the function calls itself unsaturated
lengthGrowth :: CostCtx -> S.Set Name -> Name -> ([Name], Core) -> M.Map Name Integer
lengthGrowth ctx grp owner (ps, body) =
  case edgesOf S.empty M.empty body of
    Nothing -> M.empty
    Just calls ->
      M.fromList [ (p, k) | (i, p) <- zip [0 :: Int ..] ps
                 , Just ks <- [mapM (\args -> growth p (args !! i)) calls]
                 , let k = maximum (0 : ks) ]
  where
    arity = length ps
    -- the arguments of each self-call, each argument as its growth over
    -- (parameter, cells) where known
    edgesOf bound al = \case
      CLet x a b -> (++) <$> edgesOf bound al a
                         <*> edgesOf (S.insert x bound) (bind x (shape bound al a) (bind (pairKey x) (shape bound al =<< readBeside ctx a) al)) b
      CLam xs b -> edgesOf (bound <> S.fromList xs) (foldr M.delete al xs) b
      CIf c t f -> concat <$> mapM (edgesOf bound al) [c, t, f]
      CMk _ _ fs -> concat <$> mapM (edgesOf bound al) fs
      CTagEq _ _ x -> edgesOf bound al x
      CProj _ x -> edgesOf bound al x
      app@CApp {} ->
        let (h, args) = spineOf app
         in case h of
              CVar g | S.member g grp && S.notMember g bound ->
                if g == owner && length args == arity
                  then (\inner -> map (shape bound al) args : inner) <$> (concat <$> mapM (edgesOf bound al) args)
                  else Nothing
              _ -> concat <$> mapM (edgesOf bound al) (h : args)
      CVar g | S.member g grp && S.notMember g bound -> Nothing
      _ -> Just []
    -- an expression's shape: some parameter with k cells in front
    shape bound al = \case
      CVar x | Just g <- M.lookup x al -> Just g
             | x `elem` ps, S.notMember x bound -> Just (x, 0)
      CMk 2 1 [_, rest] -> bump 1 <$> shape bound al rest
      CProj 1 (CVar t) | Just g <- M.lookup (pairKey t) al -> Just g
      e | Just (from, k) <- resized ctx e -> bump k <$> shape bound al from
        | otherwise -> case spineOf e of
            (CVar c, [_, rest]) | S.notMember c bound, isCons c -> bump 1 <$> shape bound al rest
            _ -> Nothing
    bind x = maybe (M.delete x) (M.insert x)
    bump j (p, k) = (p, k + j)
    isCons c = case M.lookup c (ccProg ctx) of
      Just (cps, CMk 2 1 fs) -> length cps == 2 && length fs == 2
      _ -> False
    growth p = \case
      Just (q, k) | q == p -> Just k
      _ -> Nothing

stableArgs :: S.Set Name -> Name -> ([Name], Core) -> S.Set Name
stableArgs grp owner (ps, body) = scan (S.fromList ps) (M.fromList [(p, p) | p <- ps]) body
  where
    allParams = S.fromList ps
    meet = foldr S.intersection allParams
    value aliases (CVar x) = M.lookup x aliases
    value _ _ = Nothing
    scan bound aliases = \case
      CLet x a b ->
        let aliases' = maybe (M.delete x aliases) (\p -> M.insert x p aliases) (value aliases a)
         in scan bound aliases a `S.intersection` scan (S.insert x bound) aliases' b
      CLam xs b -> scan (bound <> S.fromList xs) (foldr M.delete aliases xs) b
      CIf c a b -> meet (map (scan bound aliases) [c, a, b])
      CMk _ _ xs -> meet (map (scan bound aliases) xs)
      CTagEq _ _ x -> scan bound aliases x
      CProj _ x -> scan bound aliases x
      app@CApp {} ->
        let (h, args) = spineOf app
            nested = meet (map (scan bound aliases) (h : args))
         in case h of
              CVar n | S.member n grp && S.notMember n bound -> nested `S.intersection`
                (if n == owner then S.fromList [p | (p, a) <- zip ps args, value aliases a == Just p] else S.empty)
              _ -> nested
      _ -> allParams

-- A termination measure bounds recursive DEPTH, not the number of invocations
-- in a branching call tree. The linear multiplier in costRecursiveGroup is
-- valid only when at most one saturated group call executes on any path. Count
-- strict arguments/conditions/sequences, take max across exclusive branches,
-- and refuse escaped/partial recursive entries: an indirect consumer can
-- invoke those an unknown number of times. Lexical bindings cannot acquire the
-- authority of a global with the same spelling.
linearCalls :: Prog -> S.Set Name -> ([Name], Core) -> Bool
linearCalls prog grp (ps, body) = case count (S.fromList ps) body of Just n -> n <= 1; Nothing -> False
  where
    add a b = (+) <$> a <*> b
    total = foldr add (Just (0 :: Integer))
    count bound = \case
      CVar n | S.member n grp && S.notMember n bound -> Nothing
      CVar _ -> Just 0
      CInt _ -> Just 0
      CStr _ -> Just 0
      CErr _ -> Just 0
      CLet n a b -> add (count bound a) (count (S.insert n bound) b)
      CIf c a b -> add (count bound c) (max <$> count bound a <*> count bound b)
      CMk _ _ xs -> total (map (count bound) xs)
      CTagEq _ _ x -> count bound x
      CProj _ x -> count bound x
      CLam xs b -> case count (bound <> S.fromList xs) b of Just 0 -> Just 0; _ -> Nothing
      app@CApp {} ->
        let (h, args) = spineOf app
            nested = total (map (count bound) args)
         in case h of
              CVar n | S.member n grp && S.notMember n bound ->
                if length args == length (fst (prog M.! n)) then add (Just 1) nested else Nothing
              _ -> add (count bound h) nested

-- the measure as a cost over this function's CORE parameter names
measureFor :: CostCtx -> Name -> Maybe (Cost, Integer)
measureFor ctx n = do
  m <- M.lookup n (ccMeasures ctx)
  let (ps, _) = ccProg ctx M.! n
      ren = M.fromList (zip (mParams m) ps)
      core x = M.findWithDefault x x ren
  case mKind m of
    MStructural x -> Just (CLen (core x), mStep m)
    MLinear cs k0 -> Just (CAdd ([CMul [CN c, CP (core x)] | (x, c) <- M.toList cs, c /= 0] ++ [CN k0]), mStep m)

rZero :: R
rZero = R (CN 0) (CN 0) (CN 0) []

-- allocation stays in the pool: live follows alloc
rAlloc :: Cost -> Cost -> R
rAlloc w a = R w a a []

rPlus :: R -> R -> R
rPlus (R w1 a1 l1 s1) (R w2 a2 l2 s2) = R (CAdd [w1, w2]) (CAdd [a1, a2]) (CAdd [l1, l2]) (s1 ++ s2)

rBranch :: R -> R -> R
rBranch (R w1 a1 l1 s1) (R w2 a2 l2 s2) = R (CMax [w1, w2]) (CMax [a1, a2]) (CMax [l1, l2]) (s1 ++ s2)

-- (work, alloc, live, per-step loop costs) of an expression
costExpr :: CostCtx -> M.Map Name CostEq -> S.Set Name -> M.Map Name Name -> M.Map Name Cost -> Core -> R
costExpr ctx done grp params sub = go
  where
    prog = ccProg ctx
    globals = ccGlobals ctx
    -- the clause lowering binds each pattern variable to its argument
    -- (`let f = a1_7`): both names stand for the parameter
    paramOf v = M.lookup v params
    sumR = foldr rPlus rZero
    go e = case e of
      CVar v
        | S.member v globals, M.notMember v sub -> -- a global as a value: a closure cell
            let ar = length (fst (prog M.! v)) in rAlloc (CN 1) (CN (cellBytes (max 1 ar)))
        | otherwise -> rZero
      CInt _ -> rZero
      CStr _ -> rZero
      CErr _ -> rZero
      CLam _ _ -> rAlloc (CO "unlifted-lambda") (CO "unlifted-lambda")
      CLet x a b ->
        let ra = go a
            sub' = lengthsOf x a (M.insert x (fromMaybe (CV "?") (symOfExpr ctx params sub a)) sub)
            params' = case a of
              CVar v | Just p <- paramOf v -> M.insert x p params
              _ | Just p <- sameMapLin params a -> M.insert x p params
                | Just p <- mapLinRead params a -> M.insert (mapLinReadKey x) p (M.delete x params)
              _ -> M.delete x params
         in rPlus ra (costExpr ctx done grp params' sub' b)
      CIf c t f -> rPlus (rAlloc (CN 1) (CN 0)) (rPlus (go c) (arms t f))
      CMk _ _ fs -> rPlus (rAlloc (CN 1) (CN (cellBytes (length fs)))) (sumR (map go fs))
      CTagEq _ _ x -> rPlus (rAlloc (CN 1) (CN 0)) (go x)
      CProj _ x -> rPlus (rAlloc (CN 1) (CN 0)) (go x)
      CApp {} -> costApp ctx done grp params sub go (spineOf e)
    -- A bound is for a run that returns, so an arm that never does is no part
    -- of the report's: a failed check costs its test, not the message
    -- (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, D5).
    arms t f = case (stops (ccStopping ctx) shadowed t, stops (ccStopping ctx) shadowed f) of
      (True, False) | reporting ctx -> go f
      (False, True) | reporting ctx -> go t
      _ -> rBranch (go t) (go f)
    shadowed = M.keysSet sub
    lengthsOf x a known
      | reporting ctx = slot x (Just a) (slot (pairKey x) (readBeside ctx a) known)
      | otherwise = known
    slot x value known = case value of
      Just v | l <- lenOfExpr ctx params sub v, not (hasOmega l) ->
        M.insert (lengthKey x) l ((if exactLength ctx params sub v then M.insert (exactKey x) l else M.delete (exactKey x)) known)
      _ -> M.delete (lengthKey x) (M.delete (exactKey x) known)

costApp :: CostCtx -> M.Map Name CostEq -> S.Set Name -> M.Map Name Name -> M.Map Name Cost -> (Core -> R) -> (Core, [Core]) -> R
costApp ctx done grp params sub go (h, args) =
  let prog = ccProg ctx
      globals = ccGlobals ctx
      seen g = effectiveEq (ccDeclared ctx) g <$> M.lookup g done
      paramOf v = M.lookup v params
      symOf = symOfExpr ctx params sub
      lenOf = lenOfExpr ctx params sub
      -- the per-application cost of a function-valued argument
      fnWork a = case spineOf a of
        (CVar g, []) | Just p <- paramOf g -> CW p
        (CVar g, _) | S.member g globals, M.notMember g sub -> opaqueParams (ceWork (fromMaybe (opaqueEq g) (seen g)))
        _ -> CO "?"
      fnAlloc a = case spineOf a of
        (CVar g, []) | Just p <- paramOf g -> CA p
        (CVar g, _) | S.member g globals, M.notMember g sub -> opaqueParams (ceAlloc (fromMaybe (opaqueEq g) (seen g)))
        _ -> CO "?"
      -- how many more arguments a function value takes
      takes a = case spineOf a of
        (CVar g, given) | M.notMember g sub, Just (ps, _) <- M.lookup g prog -> Just (length ps - length given)
        _ -> Nothing
      rargs = foldr rPlus rZero (map go args)
   in case h of
        CVar g
          | M.member g sub -> case paramOf g of
              Just p -> rPlus (R (CAdd [CN 1, CW p]) (CA p) (CA p) []) rargs
              Nothing -> rPlus (rAlloc (CAdd [CN 1, CO "?"]) (CO "?")) rargs
          | S.member g grp, M.notMember g sub ->
              -- a call within the recursive group: one unit; costRecursiveGroup
              -- multiplies the call-count factor in
              rPlus (rAlloc (CN 1) (CN 0)) rargs
          | S.member g globals, M.notMember g sub ->
              let (ps, _) = prog M.! g
                  ar = length ps
                  CostEq gw ga gl _ = fromMaybe (opaqueEq g) (seen g)
               in if length args < ar
                    -- pap_t = header + fn/arity/nargs + arity value slots (64-bit model).
                    -- fpr_applyN reserves full arity, not just supplied arguments.
                    then rPlus (rAlloc (CN 1) (CN (32 + 8 * fromIntegral ar))) rargs
                    else if length args > ar
                      -- the returned callable's arity/body/allocation are not known here
                      then rPlus (R (CAdd [CN 1, CO ("over-application:" ++ g)])
                        (CO ("over-application:" ++ g)) (CO ("over-application:" ++ g)) []) rargs
                    else
                      let given = zip ps args ++ fieldsGiven ctx (zip ps args) [gw, ga, gl]
                          vals = M.fromList [(p, fromMaybe (CV "?") (symOf a)) | (p, a) <- given]
                          lens = M.fromList [(p, lenOf a) | (p, a) <- given]
                          works = M.fromList [(p, fnWork a) | (p, a) <- zip ps args]
                          allocs = M.fromList [(p, fnAlloc a) | (p, a) <- zip ps args]
                          inst bound = substC vals (admitLengths ctx params sub bound (map fst given) (map snd given) lens) works allocs bound
                          extra = length args - ar -- over-application: one apply each
                       in rPlus (R (CAdd [CN (1 + fromIntegral extra), inst gw]) (inst ga) (inst gl) []) rargs
          -- Sys.arena g: g's allocations live only until the arena is
          -- torn down; the caller's pool gets the closure and a copy
          -- of the result (a size the pass does not know)
          | g == "Sys.arena", [f] <- args ->
              let fw = fnWork f; fa = fnAlloc f
               in rPlus (R (CAdd [CN 2, fw]) (CAdd [CN 24, CO "?len"]) (CAdd [fa, CN 24, CO "?len"]) []) rargs
          -- Sys.loop s step and Sys.loopWith v s step: PERSISTENT loops.  The
          -- total work is not bounded by anything in the program (it runs until
          -- the step says stop), so each is the opaque loop; what IS bounded is
          -- one step, reported separately.  Each step is an arena: live is one
          -- step's allocation plus the state held at most twice.
          | g == "Sys.loop", [_, step] <- args ->
              let sw = fnWork step; sa = fnAlloc step
               in rPlus (R (CO "loop:Sys.loop") (CO "?len") (CAdd [sa, CMul [CN 2, CO "?len"]]) [(sw, sa, sa)]) rargs
          | g == "Sys.loopWith", [_, _, step] <- args ->
              let sw = fnWork step; sa = fnAlloc step
               in rPlus (R (CO "loop:Sys.loopWith") (CO "?len") (CAdd [sa, CMul [CN 2, CO "?len"]]) [(sw, sa, sa)]) rargs
          -- sortListWith cmp xs (List.sortWith's engine, runtime.c): a
          -- bottom-up merge calls `cmp` at most n·⌈log2 n⌉ times, and
          -- ⌈log2 n⌉ <= 62 for any list a 64-bit (or 32-bit) word can
          -- count, so 62·n comparisons bound it linearly.  The rest is
          -- one walk to count, one to gather, n fresh cons cells
          -- (24 bytes each), and 3n words (24n bytes) of raw scratch
          -- that are live during the sort and freed before it returns.
          | g == "sortListWith", [f, xs] <- args ->
              let n = lenOf xs
                  cmps = CMul [CN 62, n]
                  w = CAdd [CN 1, CMul [CN 3, n], CMul [cmps, CAdd [CN 1, fnWork f]]]
                  a = CAdd [CMul [CN 24, n], CMul [cmps, fnAlloc f]]
               in rPlus (R w a (CAdd [a, CMul [CN 24, n]]) []) rargs
          | ForReport numbers _ <- ccPrices ctx, Just r <- reportCostOf numbers symOf lenOf fnWork fnAlloc takes (nullary prog sub) g args -> rPlus r rargs
          | Just r <- mapLinCost symOf lenOf fnWork fnAlloc g args -> rPlus r rargs
          | Just (pw, pa) <- primCostOf g (map lenOf args) -> rPlus (rAlloc pw pa) rargs
          | plain <- fst (operands g) -> rPlus (rAlloc (CAdd [CN 1, CO plain]) (CO plain)) rargs -- an undeclared primitive
        _ -> rPlus (go h) (rPlus (rAlloc (CAdd [CN 1, CO "?"]) (CO "?")) rargs)

-- the Int-linear fragment of an argument, over the caller's parameters
symOfExpr :: CostCtx -> M.Map Name Name -> M.Map Name Cost -> Core -> Maybe Cost
symOfExpr ctx params sub = go
  where
    go = \case
      e | Just x <- lengthRead ctx e, exactLength ctx params sub x, l <- lenOfExpr ctx params sub x, not (hasOmega l) -> Just l
      CInt k -> Just (CN k)
      CVar v
        | Just p <- M.lookup v params -> Just (CP p)
        | Just c <- M.lookup v sub, not (hasOmega c) -> Just c
      e@(CProj _ _) | Just p <- placeOf ctx params sub e -> Just (CP p) -- an Int field of a parameter
      CApp (CApp (CVar "+") a) b -> (\x y -> CAdd [x, y]) <$> go a <*> go b
      CApp (CApp (CVar "-") a) b -> (\x y -> CAdd [x, CMul [CN (-1), y]]) <$> go a <*> go b
      CApp (CApp (CVar "*") (CInt k)) b -> (\y -> CMul [CN k, y]) <$> go b
      CApp (CApp (CVar "*") a) (CInt k) -> (\x -> CMul [CN k, x]) <$> go a
      e -> go =<< readField ctx e

-- the length of an argument where it is known: a parameter's own length, a
-- literal's, a list's cells, a verified result size; else opaque
lenOfExpr :: CostCtx -> M.Map Name Name -> M.Map Name Cost -> Core -> Cost
lenOfExpr ctx params sub = go
  where
    prog = ccProg ctx
    report = reporting ctx
    go a = case a of
      CVar v | Just l <- M.lookup (lengthKey v) sub -> l
      CVar v | Just p <- M.lookup v params -> CLen p
      CVar v | Just c <- M.lookup v sub, isSize c -> lenOfSym c -- a let-bound field of a parameter
      CProj 1 (CVar t) | Just l <- M.lookup (lengthKey (pairKey t)) sub -> l
      CInt _ | report -> CN 1 -- as a hash table's key
      CProj _ _ | Just p <- placeOf ctx params sub a -> CLen p -- a field of a parameter: its length
      CStr str -> CN (fromIntegral (length str))
      CMk 2 0 [] -> CN 0 -- builtin Nil, not any nullary constructor
      CMk 2 1 [_, rest] -> CAdd [CN 1, go rest] -- a cons cell: a literal list
      _ | Just (from, k) <- resized ctx a -> CAdd [CN k, go from]
        | Just x <- readField ctx a -> go x
        | report, isInt a -> CN 1
      _ -> case spineOf a of
        (CVar g, [_]) | report, fst (operands g) `elem` ["Vector.Lin.new", "Vector.Lin.newAs"] -> CN 0
        -- constructors are globals whose body is the cell: a literal
        -- list is Cons applied to an element and the rest
        (CVar c, [_, rest]) | isListCon prog sub c 1 2 -> CAdd [CN 1, go rest]
        (CVar c, []) | isListCon prog sub c 0 0 -> CN 0
        -- a call to a function with a declared result size: substitute
        (CVar g, gargs)
          | M.notMember g sub, Just sz <- M.lookup g (ccVerifiedSizes ctx),
            Just (ps, _) <- M.lookup g prog,
            length gargs == length ps ->
              substC
                (M.fromList [(p, fromMaybe (CV "?") (symOfExpr ctx params sub x)) | (p, x) <- zip ps gargs])
                (admitLengths ctx params sub sz ps gargs (M.fromList [(p, go x) | (p, x) <- zip ps gargs]))
                M.empty
                M.empty
                sz
        _ -> CO "?len" -- the length of a computed value (a rendered string, a built list)
    -- arithmetic the pass can read makes an Int, a table's key again
    isInt a = case spineOf a of
      (CVar op, _ : _) -> op `elem` ["+", "-", "*"] && symOfExpr ctx params sub a /= Nothing
      _ -> False
    isSize = \case CP _ -> True; _ -> False
    lenOfSym = \case CP p -> CLen p; c -> c

-- A verified result-size upper bound is not an exact length. It
-- cannot be substituted into a decreasing resource expression. Keep
-- such arguments opaque and non-cancellable instead of guessing.
admitLengths :: CostCtx -> M.Map Name Name -> M.Map Name Cost -> Cost -> [Name] -> [Core] -> M.Map Name Cost -> M.Map Name Cost
admitLengths ctx params sub bound ps args lengths
  | M.null (ccDeclared ctx) && M.null (ccVerifiedSizes ctx) = lengths
  | monotoneLengths bound = lengths
  | otherwise = M.fromList [(p, if exactLength ctx params sub x then M.findWithDefault (CO "?len") p lengths
                        else CV ("?length:" ++ p)) | (p, x) <- zip ps args]

exactLength :: CostCtx -> M.Map Name Name -> M.Map Name Cost -> Core -> Bool
exactLength ctx params sub = go
  where
    go = \case
      CVar v | Just _ <- M.lookup v params -> True
      CVar v | Just (CP _) <- M.lookup v sub -> True
      CVar v -> M.member (exactKey v) sub
      CProj 1 (CVar t) | M.member (exactKey (pairKey t)) sub -> True
      e@(CProj _ _) | Just _ <- placeOf ctx params sub e -> True
      CStr _ -> True
      CMk 2 0 [] -> True
      CMk 2 1 [_, rest] -> go rest
      a | Just (from, _) <- resized ctx a -> go from
        | Just x <- readField ctx a -> go x
      a -> case spineOf a of
        (CVar c, []) | isListCon (ccProg ctx) sub c 0 0 -> True
        (CVar c, [_, rest]) | isListCon (ccProg ctx) sub c 1 2 -> go rest
        (CVar g, [_]) | reporting ctx -> fst (operands g) `elem` ["Vector.Lin.new", "Vector.Lin.newAs"]
        _ -> False

-- a field of a parameter, by the name the equations use for it.  For the
-- report it may be a field of a field, or read through a let.
placeOf :: CostCtx -> M.Map Name Name -> M.Map Name Cost -> Core -> Maybe Name
placeOf ctx params sub = \case
  CProj i x -> fieldName i <$> owner x
  _ -> Nothing
  where
    owner = \case
      CVar v | Just p <- M.lookup v params -> Just p
             | reporting ctx, Just (CP p) <- M.lookup v sub -> Just p
      CProj i x | reporting ctx -> fieldName i <$> owner x
      _ -> Nothing
    fieldName i p = p ++ ".#" ++ show i

-- For the report: the fields of its parameters that a callee's equations name,
-- each with that field of what the call gives.
fieldsGiven :: CostCtx -> [(Name, Core)] -> [Cost] -> [(Name, Core)]
fieldsGiven ctx given bounds =
  [ (name, foldl (flip part) x is)
  | reporting ctx, name <- S.toList (foldMap names bounds)
  , (p, path@(_ : _)) <- [break (== '.') name], Just is <- [indexes path], Just x <- [lookup p given] ]
  where
    part i = \case
      CMk _ _ fs | f : _ <- drop i fs -> f
      x -> CProj i x
    indexes = \case
      "" -> Just []
      '.' : '#' : rest | (i@(_ : _), more) <- span isDigit rest -> (read i :) <$> indexes more
      _ -> Nothing
    names = \case
      CP p -> S.singleton p
      CLen p -> S.singleton p
      CAdd xs -> foldMap names xs
      CMul xs -> foldMap names xs
      CMax xs -> foldMap names xs
      CMin xs -> foldMap names xs
      CNat e -> names e
      CDivC e _ -> names e
      _ -> S.empty

reporting :: CostCtx -> Bool
reporting ctx = ccPrices ctx /= ForPlacement

-- what a function knows of its own parameters: each stands for itself
parameters :: CostCtx -> Name -> [Name] -> M.Map Name Cost
parameters ctx n ps = M.fromList ([(p, CP p) | p <- ps] ++ case ccPrices ctx of
  ForReport _ ints -> [(lengthKey p, CN 1) | p <- ps, S.member p (M.findWithDefault S.empty n ints)]
  ForPlacement -> [])

-- | For the report: what a call asks the length of.
lengthRead :: CostCtx -> Core -> Maybe Core
lengthRead ctx e = case spineOf e of
  (CVar g, [x]) | reporting ctx, fst (operands g) `elem` ["String.len", "Vector.len", "$vec.len"] -> Just x
  _ -> Nothing

-- | For the report: a value exactly k longer than another one it names.
resized :: CostCtx -> Core -> Maybe (Core, Integer)
resized ctx e = case spineOf e of
  (CVar g, args@(_ : _))
    | reporting ctx, Just (arity, k) <- M.lookup (fst (operands g)) table, length args == arity -> Just (last args, k)
  _ -> Nothing
  where
    table = M.fromList (
      [ (vector ++ op, (arity, k)) | vector <- ["Vector.", "Vector.Lin."]
        , (op, arity, k) <- [("set", 3, 0), ("push", 2, 1), ("map", 2, 0), ("fromList", 1, 0), ("toList", 1, 0)] ]
      ++ [(op, (3, 0)) | op <- storeNames]
      ++ [("Vector.Lin.freeze", (1, 0)), ("Vector.Lin.mapSame", (2, 0)), ("Vector.Lin.fromListAs", (2, 0)), ("Vector.Lin.mapAs", (3, 0))])

-- | For the report: the linear vector a read answers beside its result.
readBeside :: CostCtx -> Core -> Maybe Core
readBeside ctx e = case spineOf e of
  (CVar g, args@(_ : _))
    | reporting ctx, fst (operands g) `elem` ["Vector.Lin.get", "Vector.Lin.len", "Vector.Lin.fold"] -> Just (last args)
  _ -> Nothing

-- | For the report: a call that only reads one field of its argument, such as
-- the String of a Bytes, as that field.
readField :: CostCtx -> Core -> Maybe Core
readField ctx e = case spineOf e of
  (CVar g, [a]) | reporting ctx, Just ([p], body) <- M.lookup g (ccProg ctx) -> (`CProj` a) <$> field (S.singleton p) body
  _ -> Nothing
  where
    -- `whole` are the names of the argument itself
    field whole = \case
      CProj i (CVar v) | S.member v whole -> Just i
      CLet x (CVar v) b | S.member v whole -> field (S.insert x whole) b
      CLet x a (CVar y) | x == y -> field whole a
      CIf (CTagEq _ _ (CVar v)) t (CErr _) | S.member v whole -> field whole t
      _ -> Nothing

-- | The functions that end in `error` whatever they are given.
stoppingFunctions :: Prog -> S.Set Name
stoppingFunctions prog = grow S.empty
  where
    grow known
      | S.size next == S.size known = known
      | otherwise = grow next
      where next = M.keysSet (M.filter (\(ps, body) -> stops known (S.fromList ps) body) prog)

-- | An expression that never returns: every way through it reaches `error`, or a
-- call of one of `known`.  `shadowed` names are not the functions they spell.
stops :: S.Set Name -> S.Set Name -> Core -> Bool
stops known = go
  where
    go shadowed e = case e of
      CErr _ -> True
      CLet x a b -> go shadowed a || go (S.insert x shadowed) b
      CIf c t f -> go shadowed c || (go shadowed t && go shadowed f)
      CMk _ _ fs -> any (go shadowed) fs
      CTagEq _ _ x -> go shadowed x
      CProj _ x -> go shadowed x
      CApp _ _ -> let (h, args) = spineOf e in any (go shadowed) args || case h of
        CVar g -> S.notMember g shadowed && (g == "error" || S.member g known)
        _ -> False
      CVar g -> S.notMember g shadowed && S.member g known
      _ -> False

-- a constructor without fields, written out or by its global's name
nullary :: Prog -> M.Map Name Cost -> Core -> Bool
nullary prog sub = \case
  CMk _ _ [] -> True
  CVar c | M.notMember c sub, Just ([], CMk _ _ []) <- M.lookup c prog -> True
  _ -> False

isListCon :: Prog -> M.Map Name Cost -> Name -> Int -> Int -> Bool
isListCon prog sub c variant ar = case if M.member c sub then Nothing else M.lookup c prog of
  Just (ps, CMk 2 actual fs) -> actual == variant && length ps == ar && length fs == ar
  _ -> False

-- A MapLin handed back by an operation that cannot grow it has the
-- slot count it came in with: its `len` is the parameter's.  A read
-- answers (result, map); the map is field 1 of the pair.
sameMapLin :: M.Map Name Name -> Core -> Maybe Name
sameMapLin params a = case a of
  CProj 1 (CVar t) -> M.lookup (mapLinReadKey t) params
  _ -> case spineOf a of
    (CVar g, args@(_ : _))
      | g `elem` ["mapLinSetAt", "mapLinRemoveAt", "mapLinRemove",
                  "fixedmapSetAt", "fixedmapRemoveAt", "fixedmapRemove", "fixedmapGrowable"], CVar v <- last args -> M.lookup v params
    _ -> Nothing

mapLinRead :: M.Map Name Name -> Core -> Maybe Name
mapLinRead params a = case spineOf a of
  (CVar g, args@(_ : _))
    | g `elem` ["mapLinSlot", "mapLinValueAt", "mapLinSize", "mapLinCapacity", "mapLinFold", "mapLinToList",
                "fixedmapSlot", "fixedmapValueAt", "fixedmapSize", "fixedmapCapacity", "fixedmapFold", "fixedmapToList",
                -- a FixedMap never grows, so its inserts answer (stored?, the same map)
                "fixedmapInsert", "fixedmapInsertWith"],
      CVar v <- last args -> M.lookup v params
  _ -> Nothing

-- (work, alloc, live) of one MapLin primitive call, args costed by the caller
--
-- The MapLin engine (runtime/vec.c; docs/2026-11-10-MUTMAP.md).
-- `len m` of a MapLin is its slot count C (a power of two,
-- at most 3/4 full); `len k` the key's length (String
-- bytes; an Int key's is unknown here, and costs 1).  A
-- probe visits at most C slots and compares |k| bytes
-- only where the stored hash is equal; growth to 2C
-- re-places every entry by its stored hash, at most 2C
-- slots each in the worst (flooded) case, and is charged
-- to the insert that triggers it.  Columns: 3 words per
-- slot plus 3 column headers and the 8-slot minimum.
mapLinCost :: (Core -> Maybe Cost) -> (Core -> Cost) -> (Core -> Cost) -> (Core -> Cost) -> Name -> [Core] -> Maybe R
mapLinCost symOf lenOf fnWork fnAlloc g args = case (g, args) of
  ("strHash", [k]) -> Just (rAlloc (CAdd [CN 1, lenOf k]) (CN 0))
  ("intHash", [_]) -> Just (rAlloc (CN 1) (CN 0))
  ("mapLinStrings", [n]) -> Just (fresh (natOf n))
  ("mapLinInts", [n]) -> Just (fresh (natOf n))
  ("mapLinReserve", [n, m]) ->
    let c = lenOf m
        nn = slotsFor (natOf n)
     in Just (R (CAdd [CN 1, CMul [CN 3, nn], c, CMul [c, nn]]) (CAdd [CN 48, CMul [CN 24, nn]])
                (CAdd [CN 48, CMul [CN 24, nn], CMul [CN 24, c]]) [])
  ("mapLinInsert", [k, _, m]) -> Just (insertR k m)
  ("mapLinInsertWith", [f, k, _, m]) -> Just (rPlus (insertR k m) (R (fnWork f) (fnAlloc f) (fnAlloc f) []))
  ("mapLinSlot", [k, m]) -> Just (rAlloc (probeW k m) (CN 24))
  ("mapLinValueAt", [_, _]) -> Just (rAlloc (CN 1) (CN 24))
  ("mapLinSetAt", [_, _, _]) -> Just (rAlloc (CN 1) (CN 0))
  ("mapLinRemoveAt", [_, m]) -> Just (rAlloc (CAdd [CN 1, lenOf m]) (CN 0))
  ("mapLinRemove", [k, m]) -> Just (rAlloc (CAdd [probeW k m, lenOf m]) (CN 0))
  ("mapLinSize", [_]) -> Just (rAlloc (CN 1) (CN 24))
  ("mapLinCapacity", [_]) -> Just (rAlloc (CN 1) (CN 24))
  -- one call of f per entry (at most C), each through two
  -- partial applications of at most 56 bytes, freed at once
  ("mapLinFold", [f, _, m]) ->
    let c = lenOf m
     in Just (R (CAdd [CN 1, CMul [c, CAdd [CN 4, fnWork f]]])
                (CAdd [CN 24, CMul [c, CAdd [CN 112, fnAlloc f]]])
                (CAdd [CN 24, CMul [c, CAdd [CN 112, fnAlloc f]]]) [])
  -- a (key, value) pair and a cell per entry, and the Nil
  ("mapLinToList", [m]) -> let c = lenOf m in Just (rAlloc (CAdd [CN 1, c]) (CAdd [CN 32, CMul [CN 48, c]]))
  ("mapLinFree", [_]) -> Just (rAlloc (CN 1) (CN 0))
  -- std/fixedmap: the same table, never grown.  An insert is one
  -- probe sequence (at most C slots; the runtime's limit of n <= 3C/4
  -- entries makes it at most n + 1, which the pass cannot name), a
  -- store, and the (stored?, map) pair: no growth term at all.
  ("fixedmapStrings", [n]) -> Just (fresh (natOf n))
  ("fixedmapInts", [n]) -> Just (fresh (natOf n))
  ("fixedmapInsert", [k, _, m]) -> Just (rAlloc (CAdd [probeW k m, CN 4]) (CN 24))
  ("fixedmapInsertWith", [f, k, _, m]) -> Just (rPlus (rAlloc (CAdd [probeW k m, CN 4]) (CN 24)) (R (fnWork f) (fnAlloc f) (fnAlloc f) []))
  ("fixedmapCapacity", [_]) -> Just (rAlloc (CN 1) (CN 24))
  ("fixedmapGrowable", [_]) -> Just (rAlloc (CN 1) (CN 0))
  (_, _) | Just g' <- stripPrefix "fixedmap" g -> mapLinCost symOf lenOf fnWork fnAlloc ("mapLin" ++ g') args
  _ -> Nothing
  where
    natOf n = mkNat (fromMaybe (CO "?n") (symOf n))
    -- the slots that hold n entries at 3/4: below 8n/3 + 8
    slotsFor n = CAdd [CN 8, CMul [CN 3, n]]
    fresh n = let nn = slotsFor n in rAlloc (CAdd [CN 1, CMul [CN 3, nn]]) (CAdd [CN 160, CMul [CN 24, nn]])
    probeW k m = let c = lenOf m; kl = lenOf k in CAdd [CN 1, kl, CMul [c, CAdd [CN 1, kl]]]
    -- probe, then (at worst) grow C -> 2C: clear 2C slots, scan C, place C entries at <= 2C probes each
    insertR k m =
      let c = lenOf m
       in R (CAdd [probeW k m, CN 25, CMul [CN 7, c], CMul [CN 2, c, c]])
            (CAdd [CN 240, CMul [CN 48, c]])
            (CAdd [CN 240, CMul [CN 72, c]]) []

-- | The report's own prices (work, alloc, live), arguments costed by the
-- caller: `symOf` is an argument's value, `lenOf` its length, `takes` how many
-- more arguments a function wants, and `constant` says whether a value is a
-- constructor with no fields.
reportCostOf :: Numbers -> (Core -> Maybe Cost) -> (Core -> Cost) -> (Core -> Cost) -> (Core -> Cost) -> (Core -> Maybe Int) -> (Core -> Bool) -> Name -> [Core] -> Maybe R
reportCostOf numbers symOf lenOf fnWork fnAlloc takes constant labelled args = case (op, args) of
  (_, [a, b])
    -- the runtime compares headers first, so a value without fields settles it
    | equality, any constant args -> step
    | equality, s : _ <- [s | CStr s <- args] -> bytes (CN (fromIntegral (length s)))
    | equality, or [True | CInt _ <- args] -> step
    | Just (Compares comparison) <- works -> case comparison of
        Parts n _ -> flat (CN n) (CN 0)
        Text -> bytes (shorter a b)
        Walk t -> flat (CO ("== on " ++ t)) (CN 0)
    | op == "strCompare" -> bytes (shorter a b)
  -- a list is walked to the place asked for
  ("!", [xs, i]) -> flat (CAdd [CN 1, case i of CInt k -> CN (max 0 k + 1); _ -> lenOf xs]) (CN 0)
  ("String.sub", [s, _, n]) ->
    let copied = CMin (lenOf s : [mkNat k | Just k <- [symOf n]])
     in flat (CAdd [CN 1, copied]) (CAdd [CN 16, copied])
  -- a field that holds a number's own bits (Compiler.DataLayout): the read of
  -- the field is counted where it is read, and an I64 is boxed again
  _ | op == "I64.toField" -> flat (CN 0) (CN 0)
    | op == "I64.ofField" -> flat (CN 0) (CN (i64Cell numbers))
    | Just cell' <- lookup op answers -> flat (CN 1) (CN (cell' numbers))
    | op `elem` oneStep -> step
    | Just cell' <- lookup op optional -> flat (CN 1) (CN (cellBytes 1 + cell' numbers))
    | Just IntKeys <- works -> keyed
    | otherwise -> vector
  where
    (op, works) = operands labelled
    equality = op `elem` ["==", "!="]
    flat w a = Just (rAlloc w a)
    step = flat (CN 1) (CN 0)
    bytes n = flat (CAdd [CN 1, n]) (CN 0)
    -- both lengths bound the bytes compared; take one the pass knows
    shorter a b = case filter (not . hasOmega) [lenOf a, lenOf b] of
      known@(_ : _) -> minimum known
      [] -> lenOf a
    -- an Int key hashes and compares in one step; the table keeps its length
    keyed = mapLinCost symOf (\a -> if a == last args then lenOf a else CN 1) fnWork fnAlloc op args
    each n parts = CMul [n, CAdd parts]
    -- the partial application a fold builds for a step that takes more than its
    -- two arguments, freed at once
    partial f = CN (if takes f == Just 2 then 0 else 56)

    -- runtime/vec.c on a 64-bit target.  An immutable vector is one cell of its
    -- elements, so a changed one is a copy.
    vector = case (op, args) of
      ("Vector.len", [_]) -> step
      ("Vector.get", [_, _]) -> step
      ("Vector.set", [_, _, v]) -> copy (lenOf v)
      ("Vector.push", [_, v]) -> copy (CAdd [CN 1, lenOf v])
      ("Vector.fromList", [xs]) -> flat (CAdd [CN 1, CMul [CN 2, lenOf xs]]) (cell (lenOf xs))
      ("Vector.toList", [v]) -> flat (CAdd [CN 1, lenOf v]) (CMul [CN 24, lenOf v])
      ("Vector.map", [f, v]) -> flat (CAdd [CN 1, each (lenOf v) [CN 1, fnWork f]]) (CAdd [cell (lenOf v), each (lenOf v) [fnAlloc f]])
      ("Vector.filter", [f, v]) -> flat (CAdd [CN 1, each (lenOf v) [CN 2, fnWork f]]) (CAdd [cell (lenOf v), each (lenOf v) [fnAlloc f]])
      ("Vector.fold", [f, _, v]) -> flat (CAdd [CN 1, each (lenOf v) [CN 1, fnWork f]]) (each (lenOf v) [partial f, fnAlloc f])
      ("Vector.Lin.len", [_]) -> flat (CN 1) (CN 24)
      ("$vec.len", [_]) -> step
      ("Vector.Lin.range", [from, to]) ->
        let n = mkNat (maybe (CO "?n") (\(l, h) -> CAdd [h, CN 1, CMul [CN (-1), l]]) ((,) <$> symOf from <*> symOf to))
         in flat (CAdd [CN 1, CMul [CN 3, n]]) (CAdd [CN empty, filled (Row 1 0) n])
      _ -> rowed
    copy n = flat (CAdd [CN 1, n]) (cell n)
    cell n = CAdd [CN 8, CMul [CN 8, n]]

    -- A linear vector is a header and a column of words per field of its rows;
    -- reading a row of more than one field builds it again.
    rowed = case rows of
      Nothing -> Nothing
      Just (row@(Row columns built), out) ->
        let n = lenOf (last args)
            -- the compiler's own forms take the layout first
            (plain, rest) = case op of
              "Vector.Lin.newAs" -> ("Vector.Lin.new", args)
              "Vector.Lin.fromListAs" -> ("Vector.Lin.fromList", drop 1 args)
              "Vector.Lin.mapAs" -> ("Vector.Lin.map", drop 1 args)
              _ -> (op, args)
            touch (Row c b) = CN (if b == 0 then 0 else c)
            reading = CN (1 + (if built == 0 then 0 else columns))
         in case (plain, rest) of
              ("Vector.Lin.new", [_]) -> flat (CN 1) (CN empty)
              (_, [_, _]) | op == "Vector.Lin.get" -> flat reading (CN (24 + built))
                          | "$vec.get" `isPrefixOf` op -> flat reading (CN built)
              (_, [_, _, _]) | op == "Vector.Lin.set" || "$vec.set" `isPrefixOf` op -> flat reading (CN 0)
              -- a full column moves to one twice its size
              ("Vector.Lin.push", [_, _]) -> flat (CAdd [reading, CMul [CN columns, n]]) (CAdd [CN (opened row), CMul [CN (16 * columns), n]])
              ("Vector.Lin.fromList", [_]) -> flat (CAdd [CN 1, each n [reading, CN (2 * columns)]]) (CAdd [CN empty, filled row n])
              ("Vector.Lin.toList", [_]) -> flat (CAdd [CN 1, each n [reading]]) (CMul [CN (24 + built), n])
              ("Vector.Lin.freeze", [_]) -> flat (CAdd [CN 1, each n [reading]]) (CAdd [CN 8, CMul [CN (8 + built), n]])
              ("Vector.Lin.free", [_]) -> flat (CN (1 + columns)) (CN 0)
              ("Vector.Lin.fold", [f, _, _]) -> flat (CAdd [CN 1, each n [reading, fnWork f]]) (CAdd [CN 24, each n [CN built, partial f, fnAlloc f]])
              ("Vector.Lin.filter", [f, _]) -> flat (CAdd [CN 1, each n [reading, CN columns, fnWork f]]) (each n [CN built, fnAlloc f])
              ("Vector.Lin.map", [f, _]) -> flat (CAdd [CN 1, each n [reading, fnWork f, touch out, CN (2 * width out)]])
                (CAdd [CN empty, filled out n, each n [CN built, fnAlloc f]])
              ("Vector.Lin.split", [_, _]) -> flat (CAdd [CN 1, each n [reading, CN (3 * columns)]])
                (CAdd [CN (24 + 2 * empty + opened row), filled row n, CMul [CN built, n]])
              ("Vector.Lin.dup", [_]) -> flat (CAdd [CN 1, CMul [CN columns, n]]) (CAdd [CN (24 + empty + opened row), CMul [CN (16 * columns), n]])
              _ -> Nothing
    rows | Just (Rows from to) <- works = Just (from, to)
         | any (`isSuffixOf` op) [".int", ".float"] = Just (Row 1 0, Row 1 0)
         | otherwise = Nothing
    width (Row c _) = c
    empty = 72 :: Integer -- the header
    -- the first row: the directory with a byte of kind per column, each column's
    -- own header and first 16 words, and how to rebuild nested products
    opened (Row c b) = 8 * c + max 8 c + 144 * c + (if b == 0 || b == 8 + 8 * c then 0 else 32 * (c + b `div` 16))
    -- n rows one at a time: the doublings of a column add up to below 32 bytes a row
    filled row n = CAdd [CN (opened row), CMul [CN (32 * width row), n]]

-- Operations on machine words: one instruction or a few, and an answer in the
-- word itself.  What an unbounded Int costs instead is Resource.SmallInt's to say.
oneStep :: [Name]
oneStep =
  ["band", "bor", "bxor", "BITSHIFTL", "BITSHIFTR", "BITSET", "BITCLEAR", "BITTEST", "BITMASK", "intHash", "I32.toInt", "I32.toIntU", "I64.hi", "I64.lo"]
  ++ [w ++ op | w <- ["F64.", "F32."], op <- ["<", ">", "<=", ">=", "==", "!="]]

-- One step too, and the cell the number it answers takes on the target.
answers :: [(Name, Numbers -> Integer)]
answers =
  [("I64." ++ op, i64Cell) | op <- integer ++ ["fromParts", "fromI32s", "ofF64Bits"]] ++ [("I32.toI64", i64Cell), ("I32.toI64U", i64Cell)]
  ++ [("I32." ++ op, i32Cell) | op <- integer ++ ["truncNI64", "ofF32Bits"]] ++ [("I64.hi32", i32Cell), ("I64.lo32", i32Cell)]
  ++ [("F64." ++ op, f64Cell) | op <- float ++ ["ofF32"]] ++ [(op, f64Cell) | op <- ["f64frombits", "I64.toF64", "I64.toF64U", "I64.toF64Bits", "I32.toF64", "I32.toF64U"]]
  ++ [("F32." ++ op, f32Cell) | op <- float ++ ["ofF64"]] ++ [(op, f32Cell) | op <- ["f32frombits", "I32.toF32", "I32.toF32U", "I32.toF32Bits"]]
  where
    integer = ["+", "-", "*", "/", "mod", "quot", "rem", "divU", "remU", "and", "or", "xor", "not", "neg", "shl", "shrU", "shr", "rotl", "rotr", "setBit", "clearBit", "mask", "truncN"]
    float = ["+", "-", "*", "/", "sqrt", "ofInt"]

-- Conversions that may not fit: the number, in an Option.
optional :: [(Name, Numbers -> Integer)]
optional = [(w ++ op, cell) | (w, cell) <- [("I32.", i32Cell), ("I64.", i64Cell)], op <- ["ofInt", "ofIntU", "ofF32", "ofF32U", "ofF64", "ofF64U"]]
  ++ [("F64.toInt", const 0), ("F32.toInt", const 0)]
