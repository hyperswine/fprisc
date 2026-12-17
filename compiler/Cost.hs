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
module Cost (Cost (..), CostEq (..), Declared (..), Verdict (..), costProgram, costProgramFor, costProgramForWithSizes, costQueries, simplifyCost, substituteCost, rebindSizeBound, checkBoundsAssuming, declaredBounds, checkBounds, checkBoundsWith, checkBoundsUnderWith, renderVerdict, substCoefs, coefsIn, resolvePrims, evalConst, omegas, prettyCost, prettyIn, inSourceNames, renameC, renderReport, hasOmega, primAllocates, allocGrows) where

import Core.Reachability (reachableFrom)
import Data.Graph (SCC (..), stronglyConnComp)
import Data.List (intercalate, nub, sort, isPrefixOf, stripPrefix)
import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import Data.Ratio (denominator, numerator)
import Core.Syntax (Core(..), Name, Prog, definitionReferences, spineOf)
import Core.Primitives (entryTickName)
import Frontend.Syntax (SExpr(..), STop(..))
import Safety (Measure (..), MeasureKind (..))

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

-- the costing environment's slot for "the pair a MapLin read answered, over
-- this parameter's map" (not a source name: '#' cannot start one)
mapLinReadKey :: Name -> Name
mapLinReadKey t = '#' : t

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
  fst (costQueries verifiedSizes roots measures declared prog)

-- The first query is closed over its dependencies. A subsequent report may
-- request other roots and reuse every solved component of the first query.
-- Keep the extra traversal lazy so an editor timeout cannot affect admission.
costQueries :: M.Map Name Cost -> S.Set Name -> M.Map Name Measure -> M.Map Name Declared -> Prog ->
  (M.Map Name (CostEq,CostEq), S.Set Name -> M.Map Name (CostEq,CostEq))
costQueries verifiedSizes roots measures declared prog = (report initial, additional)
  where
    globals = M.keysSet prog
    ctx = CostCtx verifiedSizes measures declared prog globals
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
  CNat e -> hasLength e
  CDivC e _ -> hasLength e
  _ -> False

-- the four results of costing an expression
data R = R Cost Cost Cost [(Cost, Cost, Cost)]

-- | A cost of function n, printed in n's surface parameter names.
prettyIn :: M.Map Name [Name] -> Prog -> Name -> Cost -> String
prettyIn surface prog n = prettyCost . inSourceNames surface prog n

inSourceNames :: M.Map Name [Name] -> Prog -> Name -> Cost -> Cost
inSourceNames surface prog n = renameC (M.fromList (zip params (M.findWithDefault [] n surface)))
  where params = maybe [] fst (M.lookup n prog)

renameC :: M.Map Name Name -> Cost -> Cost
renameC ren = go
  where
    r p = let (root, path) = break (== '.') p in M.findWithDefault root root ren ++ path
    go = \case
      CP p -> CP (r p)
      CLen p -> CLen (r p)
      CW p -> CW (r p)
      CA p -> CA (r p)
      CAdd xs -> CAdd (map go xs)
      CMul xs -> CMul (map go xs)
      CMax xs -> CMax (map go xs)
      CNat e -> CNat (go e)
      CDivC e k -> CDivC (go e) k
      c -> c

-- | The report for a set of functions: equations rendered in surface
-- parameter names, with the opaque terms each depends on.
renderReport :: M.Map Name [Name] -> Prog -> M.Map Name CostEq -> S.Set Name -> [Name] -> [String]
renderReport surfaceNames prog eqs liveDeclared names =
  concat
    [ [ pad n ++ "  work  <= " ++ prettyCost (rename w),
        pad "" ++ "  alloc <= " ++ prettyCost (rename a) ++ " bytes"
      ]
        ++ [pad "" ++ "  live  <= " ++ prettyCost (rename l) ++ " bytes" | simp l /= simp a || S.member n liveDeclared]
        ++ [pad "" ++ "  per scoped step: work <= " ++ prettyCost (rename sw) ++ ", alloc <= " ++ prettyCost (rename sa) ++ " bytes" | (sw, sa, _) <- steps]
        ++ [pad "" ++ "  opaque: " ++ intercalate ", " os | let os = nub (omegas w ++ omegas a ++ omegas l), not (null os)]
      | n <- names,
        Just (CostEq w a l steps) <- [M.lookup n eqs],
        let rename = inSourceNames surfaceNames prog n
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
  | Over String -- the monomial whose derived coefficient exceeds the declared one
  | Unproved [String] -- the opaque terms the derived cost depends on
  deriving (Eq, Show)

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
      | otherwise = case expansions of
          [] -> False
          (coefficient, candidates):_ ->
            (if coefficient < 0 then all else any) prove candidates
      where
        p = clean p0
        -- Removing an atom is sound only when its remaining multiplier is
        -- nonnegative. A signed multiplier keeps the exact opaque algebraic
        -- atom and causes a conservative refusal, never a sign guess.
        expansions =
          [(c, [clean (M.unionWith (+) (M.delete m p)
                  (mulP (M.singleton rest c) replacement)) | replacement <- replacements c atom])
           | (m,c) <- sortOnSign (M.toList p),
             (atom,rest) <- picks m, naturalMonomial rest,
             not (null (replacements c atom))]
    sortOnSign xs = filter ((< 0) . snd) xs ++ filter ((> 0) . snd) xs
    picks [] = []
    picks (x:xs) = (x,xs) : [(y,x:ys) | (y,ys) <- picks xs]
    replacements c = \case
      CNat e -> map polyOf [CN 0,e]
      CMax xs -> map polyOf xs
      CDivC e k | k > 0 ->
        [M.insertWith (+) [] (if c < 0 then 1 else 0)
          (M.map (/ fromIntegral k) (polyOf e))]
      _ -> []
    monomial [] = "constant"
    monomial as = intercalate "·" (map (pp . renameAtom) as)
    renameAtom = \case
      CNat e -> CNat (renameAtom e)
      CMax xs -> CMax (map renameAtom xs)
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
  { ccVerifiedSizes :: M.Map Name Cost,
    ccMeasures :: M.Map Name Measure,
    ccDeclared :: M.Map Name Declared,
    ccProg :: Prog,
    ccGlobals :: S.Set Name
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
      sub = M.fromList [(p, CP p) | p <- ps]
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
                  [_] | any isVarying (triple whole), Just split <- exitSplit ctx done grp n edges,
                        not (any isVarying (triple split)) -> split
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
exitSplit :: CostCtx -> M.Map Name CostEq -> S.Set Name -> Name -> Cost -> Maybe (Cost, Cost, Cost)
exitSplit ctx done grp n edges =
  let (ps, body) = ccProg ctx M.! n
      sub = M.fromList [(p, CP p) | p <- ps]
      costOf b = let R w a l _ = costExpr ctx done grp (M.fromList [(p, p) | p <- ps]) sub b in (w, a, l)
      stable = stableArgs grp n (ps, body)
      grown = M.fromList [ (p, CAdd [CLen p, CMul [CN k, edges]])
                         | (p, k) <- M.toList (lengthGrowth (ccProg ctx) grp n (ps, body)), S.notMember p stable ]
      (rw, ra, rl) = costOf (recPaths grp S.empty body)
      (bw, ba, bl) = costOf (exitPaths grp S.empty body)
      onRec = stableCost stable
      onExit = stableCostWith grown stable
      total r b = simp (CAdd [CMul [edges, onRec r], onExit b])
   in Just (total rw bw, total ra ba, total rl bl)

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
lengthGrowth :: Prog -> S.Set Name -> Name -> ([Name], Core) -> M.Map Name Integer
lengthGrowth prog grp owner (ps, body) =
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
                         <*> edgesOf (S.insert x bound) (maybe (M.delete x al) (\g -> M.insert x g al) (shape bound al a)) b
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
      CMk 2 1 [_, rest] -> bump <$> shape bound al rest
      e -> case spineOf e of
        (CVar c, [_, rest]) | S.notMember c bound, isCons c -> bump <$> shape bound al rest
        _ -> Nothing
    bump (p, k) = (p, k + 1)
    isCons c = case M.lookup c prog of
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
            sub' = M.insert x (fromMaybe (CV "?") (symOfExpr params sub a)) sub
            params' = case a of
              CVar v | Just p <- paramOf v -> M.insert x p params
              _ | Just p <- sameMapLin params a -> M.insert x p params
                | Just p <- mapLinRead params a -> M.insert (mapLinReadKey x) p (M.delete x params)
              _ -> M.delete x params
         in rPlus ra (costExpr ctx done grp params' sub' b)
      CIf c t f -> rPlus (rAlloc (CN 1) (CN 0)) (rPlus (go c) (rBranch (go t) (go f)))
      CMk _ _ fs -> rPlus (rAlloc (CN 1) (CN (cellBytes (length fs)))) (sumR (map go fs))
      CTagEq _ _ x -> rPlus (rAlloc (CN 1) (CN 0)) (go x)
      CProj _ x -> rPlus (rAlloc (CN 1) (CN 0)) (go x)
      CApp {} -> costApp ctx done grp params sub go (spineOf e)

costApp :: CostCtx -> M.Map Name CostEq -> S.Set Name -> M.Map Name Name -> M.Map Name Cost -> (Core -> R) -> (Core, [Core]) -> R
costApp ctx done grp params sub go (h, args) =
  let prog = ccProg ctx
      globals = ccGlobals ctx
      seen g = effectiveEq (ccDeclared ctx) g <$> M.lookup g done
      paramOf v = M.lookup v params
      symOf = symOfExpr params sub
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
                      let vals = M.fromList [(p, fromMaybe (CV "?") (symOf a)) | (p, a) <- zip ps args]
                          lens = M.fromList [(p, lenOf a) | (p, a) <- zip ps args]
                          works = M.fromList [(p, fnWork a) | (p, a) <- zip ps args]
                          allocs = M.fromList [(p, fnAlloc a) | (p, a) <- zip ps args]
                          inst bound = substC vals (admitLengths ctx params sub bound ps args lens) works allocs bound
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
          | Just r <- mapLinCost symOf lenOf fnWork fnAlloc g args -> rPlus r rargs
          | Just (pw, pa) <- primCostOf g (map lenOf args) -> rPlus (rAlloc pw pa) rargs
          | otherwise -> rPlus (rAlloc (CAdd [CN 1, CO g]) (CO g)) rargs -- an undeclared primitive
        _ -> rPlus (go h) (rPlus (rAlloc (CAdd [CN 1, CO "?"]) (CO "?")) rargs)

-- the Int-linear fragment of an argument, over the caller's parameters
symOfExpr :: M.Map Name Name -> M.Map Name Cost -> Core -> Maybe Cost
symOfExpr params sub = go
  where
    go = \case
      CInt k -> Just (CN k)
      CVar v
        | Just p <- M.lookup v params -> Just (CP p)
        | Just c <- M.lookup v sub, not (hasOmega c) -> Just c
      CProj i (CVar v) | Just p <- M.lookup v params -> Just (CP (p ++ ".#" ++ show i)) -- an Int field of a parameter
      CApp (CApp (CVar "+") a) b -> (\x y -> CAdd [x, y]) <$> go a <*> go b
      CApp (CApp (CVar "-") a) b -> (\x y -> CAdd [x, CMul [CN (-1), y]]) <$> go a <*> go b
      CApp (CApp (CVar "*") (CInt k)) b -> (\y -> CMul [CN k, y]) <$> go b
      CApp (CApp (CVar "*") a) (CInt k) -> (\x -> CMul [CN k, x]) <$> go a
      _ -> Nothing

-- the length of an argument where it is known: a parameter's own length, a
-- literal's, a list's cells, a verified result size; else opaque
lenOfExpr :: CostCtx -> M.Map Name Name -> M.Map Name Cost -> Core -> Cost
lenOfExpr ctx params sub = go
  where
    prog = ccProg ctx
    go a = case a of
      CVar v | Just p <- M.lookup v params -> CLen p
      CVar v | Just c <- M.lookup v sub, isSize c -> lenOfSym c -- a let-bound field of a parameter
      CProj i (CVar v) | Just p <- M.lookup v params -> CLen (p ++ ".#" ++ show i) -- a field of a parameter: its length
      CStr str -> CN (fromIntegral (length str))
      CMk 2 0 [] -> CN 0 -- builtin Nil, not any nullary constructor
      CMk 2 1 [_, rest] -> CAdd [CN 1, go rest] -- a cons cell: a literal list
      _ -> case spineOf a of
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
                (M.fromList [(p, fromMaybe (CV "?") (symOfExpr params sub x)) | (p, x) <- zip ps gargs])
                (admitLengths ctx params sub sz ps gargs (M.fromList [(p, go x) | (p, x) <- zip ps gargs]))
                M.empty
                M.empty
                sz
        _ -> CO "?len" -- the length of a computed value (a rendered string, a built list)
    isSize = \case CP _ -> True; _ -> False
    lenOfSym = \case CP p -> CLen p; c -> c

-- A verified result-size upper bound is not an exact length. It
-- cannot be substituted into a decreasing resource expression. Keep
-- such arguments opaque and non-cancellable instead of guessing.
admitLengths :: CostCtx -> M.Map Name Name -> M.Map Name Cost -> Cost -> [Name] -> [Core] -> M.Map Name Cost -> M.Map Name Cost
admitLengths ctx params sub bound ps args lengths
  | M.null (ccDeclared ctx) && M.null (ccVerifiedSizes ctx) = lengths
  | monotoneLengths bound = lengths
  | otherwise = M.fromList [(p, if exactLength x then M.findWithDefault (CO "?len") p lengths
                        else CV ("?length:" ++ p)) | (p, x) <- zip ps args]
  where
    exactLength = \case
      CVar v | Just _ <- M.lookup v params -> True
      CVar v | Just (CP _) <- M.lookup v sub -> True
      CProj _ (CVar v) | Just _ <- M.lookup v params -> True
      CStr _ -> True
      CMk 2 0 [] -> True
      CMk 2 1 [_, rest] -> exactLength rest
      a -> case spineOf a of
        (CVar c, []) | isListCon (ccProg ctx) sub c 0 0 -> True
        (CVar c, [_, rest]) | isListCon (ccProg ctx) sub c 1 2 -> exactLength rest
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
