{-# LANGUAGE LambdaCase #-}
-- Intent: name the Int operations a cost equation takes on trust.
--
-- An Int is exact. One that fits the tagged word (63 bits on a 64-bit target,
-- 31 on a 32-bit one) costs a step and no memory; a larger one is a heap cell
-- whose arithmetic takes time and memory with its length. The equations charge
-- every Int operation as the first kind, so they hold only while the Ints stay
-- small. This pass finds the operations where that is not proved; a declared
-- bound that rests on one is CONDITIONAL, not PROVEN
-- (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, G1).
--
-- It is an interval analysis from each function down. A parameter is any Int
-- the path to the operation allows, and a checked precondition is such a path
-- fact, so the program it reads must still carry its assumptions. A callee is
-- read again for the ranges a caller passes. A verified measure bounds how
-- often a recursion repeats, so a counter stepped once a call stays small.
-- An operation whose range is not proved is named: never assumed.
module Resource.SmallInt (Reliance(..), Operation(..), named, reliances) where

import Control.Monad (foldM)
import Control.Monad.State.Strict
import Core.Reachability (reachableFrom)
import Core.Syntax (Core(..), Name, Prog, definitionReferences, directConstructor, occurs, pastAssumption, spineOf)
import Data.Bits (shiftL, shiftR)
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import qualified Resource.Operands as Operands
import Safety (Measure(..), MeasureKind(..))

-- | One operator of one function, as a report names it.
data Operation = Operation {operationFunction :: Name, operationName :: String} deriving (Eq, Ord, Show)

-- | The operations as a person reads them, each once: `fact *`. A module's
-- qualifier is the compiler's own spelling. A program's `main` can rest on
-- hundreds, so past a few the rest are counted.
named :: S.Set Operation -> [String]
named ops = case splitAt 8 names of
  (first, rest@(_ : _ : _)) -> first ++ ["and " ++ show (length rest) ++ " more"]
  _ -> names
  where names = S.toList (S.map (\(Operation f o) -> takeWhile (/= '@') f ++ " " ++ o) ops)

-- | The operations an equation assumes to be on small Ints. A comparison takes
-- time with a large Int but no memory, so work and allocation are kept apart.
data Reliance = Reliance {workAssumes :: S.Set Operation, allocAssumes :: S.Set Operation} deriving (Eq, Show)

instance Semigroup Reliance where
  Reliance w a <> Reliance w' a' = Reliance (w <> w') (a <> a')

instance Monoid Reliance where
  mempty = Reliance S.empty S.empty

-- | What each requested function's equations assume, itself and through
-- everything it calls or passes on, for any arguments its preconditions admit.
-- `wordBytes` is the target's word (8 or 4).
reliances :: Int -> M.Map Name Measure -> Prog -> S.Set Name -> M.Map Name Reliance
reliances wordBytes measures prog requested = M.fromList (evalState (mapM one roots) start)
  where
    roots = S.toList (requested `S.intersection` M.keysSet prog)
    one n = (,) n . snd <$> summary ctx n (map (const anything) (fst (prog M.! n)))
    start = Progress M.empty M.empty Nothing M.empty mempty
    ctx = Context
      { cProg = prog, cMeasures = measures, cSmall = Range (At (negate limit)) (At (limit - 1))
      , cLongest = longest
      , cCells = longest `div` (if wordBytes == 8 then 16 else 8)
      , cLandmarks = S.fromList ([-1, 0, 1, 255, 65535, limit - 1, longest] ++ map negate [256, 65536, limit, longest])
      , cGroups = M.fromList
          [ (n, group)
            | component <- stronglyConnComp [(n, n, callees n) | n <- S.toList (reachableFrom callees S.empty roots)],
              let group = case component of AcyclicSCC _ -> S.empty; CyclicSCC ns -> S.fromList ns,
              n <- case component of AcyclicSCC n -> [n]; CyclicSCC ns -> ns ] }
    callees n = S.toList (definitionReferences (prog M.! n) `S.intersection` M.keysSet prog)
    limit = 1 `shiftL` (8 * wordBytes - 2)
    -- no String, list or Vector is longer than the address space
    longest = 1 `shiftL` (if wordBytes == 8 then 48 else 32)

-- Helpers

-- Ranges of Ints -----------------------------------------------------------

data End = Least | At !Integer | Most deriving (Eq, Ord, Show)

data Range = Empty | Range !End !End deriving (Eq, Ord, Show)

anyInt :: Range
anyInt = Range Least Most

exactly :: Integer -> Range
exactly n = Range (At n) (At n)

upTo, from :: End -> Range
upTo = Range Least
from e = Range e Most

hull, meet, plus, minus, times :: Range -> Range -> Range
hull Empty r = r
hull r Empty = r
hull (Range a b) (Range c d) = Range (min a c) (max b d)
meet (Range a b) (Range c d) | max a c <= min b d = Range (max a c) (min b d)
meet _ _ = Empty
plus (Range a b) (Range c d) = Range (addEnd a c) (addEnd b d)
plus _ _ = Empty
minus r (Range c d) = r `plus` Range (negateEnd d) (negateEnd c)
minus _ Empty = Empty
times (Range a b) (Range c d) = Range (minimum ends) (maximum ends)
  where ends = [mulEnd x y | x <- [a, b], y <- [c, d]]
times _ _ = Empty

-- the two ends of one side never add opposite infinities
addEnd, mulEnd :: End -> End -> End
addEnd (At x) (At y) = At (x + y)
addEnd (At _) e = e
addEnd e _ = e
mulEnd (At 0) _ = At 0
mulEnd _ (At 0) = At 0
mulEnd (At x) (At y) = At (x * y)
mulEnd x y = if positive x == positive y then Most else Least
  where positive e = e > At 0

negateEnd :: End -> End
negateEnd = \case Least -> Most; Most -> Least; At n -> At (negate n)

within :: Range -> Range -> Bool
within r bound = hull r bound == bound

-- the next Int either way: a strict comparison is a weak one with its neighbour
below, above :: End -> End
below = \case At n -> At (n - 1); e -> e
above = \case At n -> At (n + 1); e -> e

lowest, highest :: Range -> End
lowest = \case Range a _ -> a; Empty -> Most
highest = \case Range _ b -> b; Empty -> Least

-- What is known of a value --------------------------------------------------

data Value
  = Never -- no value arrives: a trap, or a path the facts rule out
  | Value
      { vRange :: Range -- as an Int; a value of another type is `anyInt`
      -- Against the start of one turn of a recursion, for each parameter and
      -- for the answer (`answer`): the value lies in the first range, or is
      -- that quantity plus something in the second.
      , vSteps :: M.Map Name (Range, Range)
      , vParts :: Maybe [Value] -- the fields of a cell, where they are known
      }
  deriving (Eq, Ord, Show)

answer :: Name
answer = ""

anything :: Value
anything = int anyInt

int :: Range -> Value
int Empty = Never
int r = Value r M.empty Nothing

rangeOf :: Value -> Range
rangeOf = \case Never -> Empty; v -> vRange v

join :: Value -> Value -> Value
join Never v = v
join v Never = v
join a b = Value
  { vRange = hull (vRange a) (vRange b)
  , vSteps = M.mergeWithKey (\_ (x, d) (y, e) -> Just (hull x y, hull d e))
      (M.map (fresh (vRange b))) (M.map (fresh (vRange a))) (vSteps a) (vSteps b)
  , vParts = fieldwise <$> vParts a <*> vParts b }
  where
    fresh other (start, step) = (hull start other, step)
    -- a field is read only of a constructor that has it, so the shorter cell
    -- says nothing of the rest
    fieldwise (x : xs) (y : ys) = join x y : fieldwise xs ys
    fieldwise xs [] = xs
    fieldwise [] ys = ys

-- the value with a range known of it from elsewhere
narrow :: Range -> Value -> Value
narrow r v = case v of
  Never -> Never
  _ | Empty <- r' -> Never
    | otherwise -> v {vRange = r'}
  where r' = meet r (rangeOf v)

shift :: Range -> Value -> Value
shift by v = case v of
  Never -> Never
  _ -> (int (vRange v `plus` by)) {vSteps = M.map (\(start, step) -> (start `plus` by, step `plus` by)) (vSteps v)}

-- without what only the recursion under analysis can read, two cells deep
settled :: Value -> Value
settled = go (2 :: Int)
  where
    go _ Never = Never
    go depth v = v {vSteps = M.empty, vParts = if depth == 0 then Nothing else map (go (depth - 1)) <$> vParts v}

-- | A range with each end moved out to a landmark: how a recursion's growing
-- range settles, and how callers with similar arguments share one reading.
coarse :: Context -> Value -> Value
coarse ctx v = case v of
  Never -> Never
  _ -> (settled v) {vRange = widest (vRange v), vParts = map (coarse ctx) <$> vParts (settled v)}
  where
    marks = cLandmarks ctx
    widest = \case
      Empty -> Empty
      Range a b -> Range (down a) (up b)
    down = \case At n -> maybe Least At (S.lookupLE n marks); e -> e
    up = \case At n -> maybe Most At (S.lookupGE n marks); e -> e

-- The analysis --------------------------------------------------------------

data Context = Context
  { cProg :: Prog
  , cMeasures :: M.Map Name Measure
  , cSmall :: Range -- the Ints a word holds
  , cLongest :: Integer -- the length of the longest String, list or Vector
  , cCells :: Integer -- the most cells one path through a value can cross
  , cLandmarks :: S.Set Integer
  , cGroups :: M.Map Name (S.Set Name) -- the recursion a function belongs to
  }

data Progress = Progress
  { pKnown :: M.Map (Name, [Value]) (Value, Reliance)
  , pReadings :: M.Map Name Int
  , pTurn :: Maybe (M.Map Name [Value], M.Map Name Value) -- arguments and answers assumed of the recursion being read
  , pCalls :: M.Map Name [Value] -- the arguments its own calls pass
  , pRelied :: Reliance
  }

type Reading = State Progress

-- What the names in scope are known to be, and what a local was bound to: a
-- test of `inside`, bound to `i < n`, says as much of i and n.
data Scope = Scope {sValues :: M.Map Name Value, sMeanings :: M.Map Name Core}

-- a function read with more kinds of argument than this is read for any
mostReadings :: Int
mostReadings = 12

summary :: Context -> Name -> [Value] -> Reading (Value, Reliance)
summary ctx name args = do
  progress <- get
  let given = map (coarse ctx) args
      open = map (const anything) args
      crowded = M.findWithDefault 0 name (pReadings progress) >= mostReadings
      key = (name, if crowded && M.notMember (name, given) (pKnown progress) then open else given)
  case M.lookup key (pKnown progress) of
    Just known -> pure known
    Nothing -> do
      put progress {pReadings = M.insertWith (+) name 1 (pReadings progress), pRelied = mempty}
      result <- uncurry (readFunction ctx) key
      relied <- gets pRelied
      modify' $ \p -> p { pKnown = M.insert key (settled result, relied) (pKnown p)
                        , pTurn = pTurn progress, pCalls = pCalls progress, pRelied = pRelied progress }
      pure (settled result, relied)

readFunction :: Context -> Name -> [Value] -> Reading Value
readFunction ctx name args
  | S.null group = snd <$> turn M.empty M.empty name args
  | otherwise = do
      (entered, answers) <- settle (0 :: Int) (M.singleton name args) M.empty
      (entered', answers') <- case S.toList group of
        -- one argument can be another of the turn before, and the answer any
        -- of them, so what one round learns the next passes on
        [_] | Just most <- repeats ctx name args ->
          let steady :: Int -> (M.Map Name [Value], M.Map Name Value) -> Reading (M.Map Name [Value], M.Map Name Value)
              steady 0 known = pure known
              steady rounds known = do
                known' <- tighten ctx name args most known
                if known' == known then pure known else steady (rounds - 1) known'
           in steady (length args + 2) (entered, answers)
        _ -> pure (entered, answers)
      -- the last turn is read with ranges no turn leaves, and is the one whose
      -- operations count
      modify' $ \p -> p {pRelied = mempty}
      results <- M.traverseWithKey (\n xs -> snd <$> turn entered' answers' n xs) entered'
      pure (M.findWithDefault Never name results `within'` M.findWithDefault Never name answers')
  where
    group = M.findWithDefault S.empty name (cGroups ctx)
    turn = readTurn ctx
    within' v bound = narrow (rangeOf bound) v
    settle n entered answers = do
      results <- M.traverseWithKey (turn entered answers) entered
      let entered' = M.unionWith (zipWith (grow n)) entered (M.map (map settled) (M.unionsWith (zipWith join) (map fst (M.elems results))))
          answers' = M.unionWith (grow n) answers (M.map (settled . snd) results)
      if entered' == entered && answers' == answers then pure (entered, answers) else settle (n + 1) entered' answers'
    -- a few turns as they come, then from landmark to landmark, then no end
    grow n old new
      | joined == old = old
      | n < 3 = joined
      | n < 40 = coarse ctx joined
      | otherwise = anything
      where joined = settled (join old new)

-- One turn of a function: the arguments of its calls into its own recursion,
-- and its answer.
readTurn :: Context -> M.Map Name [Value] -> M.Map Name Value -> Name -> [Value] -> Reading (M.Map Name [Value], Value)
readTurn ctx entered answers name args
  | any (== Never) args = pure (M.empty, Never)
  | otherwise = do
      let (params, body) = cProg ctx M.! name
          stepped p v = v {vSteps = M.singleton p (Empty, exactly 0)}
      modify' $ \p -> p {pTurn = Just (entered, answers), pCalls = M.empty}
      result <- value ctx name (Scope (M.fromList (zipWith (\p v -> (p, stepped p v)) params args)) M.empty) body
      calls <- gets pCalls
      pure (calls, result)

-- | How many times a verified recursion can repeat, where its measure bounds it
-- for the arguments it is entered with.
repeats :: Context -> Name -> [Value] -> Maybe Integer
repeats ctx name args = do
  m <- M.lookup name (cMeasures ctx)
  let ranges = M.fromList (zip (mParams m) (map rangeOf args))
  case mKind m of
    MStructural _ -> Just (cCells ctx)
    MLinear weights base -> case highest (foldr plus (exactly base) [exactly w `times` M.findWithDefault anyInt p ranges | (p, w) <- M.toList weights]) of
      At n -> Just (max 0 n `div` max 1 (mStep m) + 1)
      _ -> Nothing

-- A quantity that starts in a range and takes at most `most` steps from another
-- stays within the start and that many steps. This holds of an argument the
-- function hands itself, and of the answer it builds on the way back.
tighten :: Context -> Name -> [Value] -> Integer -> (M.Map Name [Value], M.Map Name Value) -> Reading (M.Map Name [Value], M.Map Name Value)
tighten ctx name args most (entered, answers) = do
  (calls, result) <- readTurn ctx entered answers name (M.findWithDefault args name entered)
  let params = fst (cProg ctx M.! name)
      bounded start v key = case M.lookup key (vSteps v) of
        Just (afresh, step) -> hull start afresh `plus` hull (exactly 0) (exactly most `times` step)
        Nothing -> anyInt
      given p entry now next = case next of
        Never -> narrow (rangeOf entry) now
        _ -> narrow (bounded (rangeOf entry) next p) now
      arguments = case M.lookup name calls of
        Nothing -> args
        Just passed -> zipWith4' given params args (M.findWithDefault args name entered) passed
      result' = case result of
        Never -> Never
        _ -> narrow (bounded Empty result answer) (settled result)
  pure (M.singleton name arguments, M.singleton name result')
  where zipWith4' f (a : as) (b : bs) (c : cs) (d : ds) = f a b c d : zipWith4' f as bs cs ds
        zipWith4' _ _ _ _ _ = []

-- The value of an expression of `owner`. Every operation on the way that is not
-- proved small is recorded.
value :: Context -> Name -> Scope -> Core -> Reading Value
value ctx owner = go
  where
    prog = cProg ctx
    go scope e = case e of
      CInt n -> pure (int (exactly n))
      CStr _ -> pure anything
      CErr _ -> pure Never
      CVar x
        | Just v <- M.lookup x (sValues scope) -> pure v
        | Just (params, _) <- M.lookup x prog -> do
            v <- enter x (map (const anything) params)
            pure (if null params then v else anything)
        | otherwise -> pure anything
      CLam params body -> do
        _ <- go (foldr (\p -> bind p anything Nothing) scope params) body
        pure anything
      -- a test the precondition pass proved emits no code: it is only a fact
      CLet x a b | Just rest <- pastAssumption b, not (occurs x rest) -> go (bind x (int (rangeIn ctx scope a)) (Just a) scope) b
      CIf c a b
        | CErr _ <- b, Just _ <- pastAssumption e -> branch True c a
        | CErr _ <- a, Just _ <- pastAssumption e -> branch False c b
      CLet x a b -> go scope a >>= \case
        Never -> pure Never
        v -> go (bind x v (Just a) scope) b
      CIf c a b -> go scope c >>= \case
        Never -> pure Never
        _ -> join <$> branch True c a <*> branch False c b
      CMk _ _ fields -> cell <$> mapM (go scope) fields
      CTagEq _ _ x -> anything <$ go scope x
      CProj i x -> part i <$> go scope x
      CRequireRep _ x -> go scope x
      CConvertRep _ x -> go scope x
      CRepOccurrence _ x -> go scope x
      CApp {} -> do
        let (h, args) = spineOf e
        values <- mapM (go scope) args
        if any (== Never) values then pure Never else apply scope h values
      where branch yes c x = maybe (pure Never) (`go` x) (assume ctx yes c scope)
    apply scope h args = case h of
      CVar g
        | M.member g (sValues scope) -> pure anything
        | Just (params, body) <- M.lookup g prog -> case compare (length args) (length params) of
            _ | Just _ <- directConstructor id (params, body), length args == length params -> pure (cell args)
            LT -> anything <$ enter g (map (const anything) params)
            EQ -> enter g args
            GT -> anything <$ enter g (take (length params) args)
        | otherwise -> primitive g args
      _ -> anything <$ go scope h
    enter g args = do
      progress <- get
      let mine = S.member g (M.findWithDefault S.empty owner (cGroups ctx))
      case pTurn progress of
        Just (_, answers) | mine -> do
          put progress {pCalls = M.insertWith (zipWith join) g args (pCalls progress)}
          pure $ case M.findWithDefault Never g answers of
            Never -> Never
            v | g == owner -> v {vSteps = M.singleton answer (Empty, exactly 0)}
              | otherwise -> v
        _ -> do
          (v, Reliance work alloc) <- summary ctx g args
          modify' $ \p -> p {pRelied = pRelied p <> Reliance (S.map (seenFrom g) work) (S.map (seenFrom g) alloc)}
          pure v
    -- An operator the prelude defines (`%`) and a helper the compiler lifted
    -- out of this function are this function's own operations to its reader.
    seenFrom g operation
      | Just operator <- lookup g preludeOperators = Operation owner operator
      | '$' : _ <- operationFunction operation = operation {operationFunction = owner}
      | otherwise = operation
    primitive :: Name -> [Value] -> Reading Value
    primitive g args = do
      let (v, workNeeds, allocNeeds) = operate ctx g args
          here = S.singleton (Operation owner (takeWhile (/= '#') g))
          needs yes = if yes then here else S.empty
      modify' $ \p -> p {pRelied = pRelied p <> Reliance (needs workNeeds) (needs allocNeeds)}
      pure v
    cell fields = if any (== Never) fields then Never else anything {vParts = Just fields}
    part i = \case
      Never -> Never
      v | Just (f : _) <- drop i <$> vParts v -> f
        | otherwise -> anything

-- the operators a program writes and core/prelude.fpr defines as functions
preludeOperators :: [(Name, String)]
preludeOperators = [("Int.mod", "%"), ("Int.pow", "^")]

bind :: Name -> Value -> Maybe Core -> Scope -> Scope
bind x v meaning (Scope values meanings) = Scope (M.insert x v values) (maybe id (M.insert x) meaning known)
  where known | M.member x values = M.delete x (M.filter (not . occurs x) meanings)
              | otherwise = meanings

-- | A primitive on Ints: what it answers, and whether its price of one step and
-- its price of no memory hold only for small operands.
operate :: Context -> Name -> [Value] -> (Value, Bool, Bool)
operate ctx labelled args = case (g, args) of
  ("+", [a, b]) -> arithmetic a b (sums a b)
  ("-", [a, b]) -> arithmetic a b (shift (exactly 0 `minus` rangeOf b) a)
  ("*", [a, b]) -> arithmetic a b (int (rangeOf a `times` rangeOf b))
  ("/", [a, b]) -> arithmetic a b (int (quotient (rangeOf a) (rangeOf b)))
  ("neg", [a]) -> arithmetic a a (int (exactly 0 `minus` rangeOf a))
  (_, [a, b])
    | g `elem` ["<", "<=", ">", ">="] -> (anything, not (small a || small b), False)
    | Just (Operands.Parts _ True) <- Operands.compared labelled -> (anything, not (settles a || settles b), False)
    | g `elem` ["band", "bor", "bxor"] -> arithmetic a b (int (bitwise g (rangeOf a) (rangeOf b)))
  ("BITSHIFTL", [a, k]) -> arithmetic a (int (exactly 0)) (int (shifted (rangeOf a) (rangeOf k)))
  ("BITSHIFTR", [a, k]) -> arithmetic a (int (exactly 0)) (int (shiftedDown (rangeOf a) (rangeOf k)))
  -- a bit of an Int is as far up as its index says
  ("BITSET", [a, k]) -> arithmetic a (int (exactly 0)) (int (bitwise "bor" (rangeOf a) (shifted (exactly 1) (rangeOf k))))
  ("BITCLEAR", [a, k]) -> arithmetic a (int (exactly 0)) (int (cleared (rangeOf a) (rangeOf k)))
  ("BITTEST", [a, _]) -> (anything, not (small a), not (small a))
  ("BITMASK", [w, o]) -> arithmetic (int (exactly 0)) (int (exactly 0)) (int (shifted (shifted (exactly 1) (rangeOf w) `minus` exactly 1) (rangeOf o)))
  -- a machine integer as an Int: one step, and a cell when it does not fit
  ("I64.toInt", [_]) -> converted (bits 63 True)
  ("I32.toInt", [_]) -> converted (bits 31 True)
  ("I32.toIntU", [_]) -> converted (bits 32 False)
  -- a constructor field that holds the integer itself: its construction
  -- checked the bounds its declaration gives
  ("Int.toField", [v]) -> (v, False, False)
  ("Int.ofField", [lo, hi, v]) -> (int (rangeOf v `meet` hull (rangeOf lo) (rangeOf hi)), False, False)
  _ -> (maybe anything id (lookup g answers), False, False)
  where
    g = fst (Operands.operands labelled)
    small v = rangeOf v `within` cSmall ctx
    -- one side with only small Ints in it settles a comparison: a cell whose
    -- fields are known to be small, or a constructor that has none
    settles v = case v of
      Value {vParts = Just fields} -> all settles fields
      _ -> small v
    arithmetic a b result = (result, not (small a && small b), not (small result))
    converted r = (int r, False, not (r `within` cSmall ctx))
    -- keep the operand whose steps a recursion can use: a counter plus one, or
    -- one plus the count of the rest
    sums a b | M.null (vSteps a) = shift (rangeOf a) b
             | otherwise = (shift (rangeOf b) a) {vSteps = M.union (vSteps (shift (rangeOf b) a)) (vSteps (shift (rangeOf a) b))}
    bits n signed = Range (At (if signed then negate (1 `shiftL` n) else 0)) (At ((1 `shiftL` n) - 1))
    lengths = Range (At 0) (At (cLongest ctx))
    places = Range (At (-1)) (At (cLongest ctx)) -- where something was found, or -1
    pairOf r = anything {vParts = Just [int r, anything]}
    answers =
      [ ("String.len", int lengths), ("String.at", int (bits 8 False)), ("strCompare", int (Range (At (-1)) (At 1)))
      , ("strFindByte", int places), ("strFindSpace", int (foldr (hull . rangeOf) lengths (drop 1 args)))
      , ("strDigits", int (cSmall ctx `hull` exactly 2))
      , ("strHash", int (cSmall ctx `meet` from (At 0))), ("intHash", int (cSmall ctx `meet` from (At 0)))
      , ("Vector.len", int lengths), ("Vector.Lin.len", pairOf lengths)
      , ("Sys.harts", int (Range (At 1) (At 65536))) ]
      ++ [(w ++ op, int (Range (At 0) (At 64))) | w <- ["I32.", "I64."], op <- ["clz", "ctz", "popcnt"]]
      ++ [(half, int (bits 32 False)) | half <- ["I64.hi", "I64.lo"]]
      ++ [(m ++ op, pairOf r) | m <- ["mapLin", "fixedmap"], (op, r) <- [("Size", lengths), ("Capacity", lengths), ("Slot", places), ("Insert", bits 1 False), ("InsertWith", bits 1 False)], m ++ op `notElem` ["mapLinInsert", "mapLinInsertWith"]]

-- The quotient's magnitude is at most the dividend's, and its sign is known
-- where both signs are. A zero divisor traps.
quotient :: Range -> Range -> Range
quotient a b
  | Empty <- a = Empty
  | Empty <- b = Empty
  | lowest a >= At 0, At k <- lowest b, k >= 1 = Range (At 0) (case highest a of At n -> At (n `div` k); e -> e)
  | lowest b >= At 0 = hull (exactly 0) (hull a (if lowest a < At 0 then exactly (-1) else Empty))
  | otherwise = hull (hull a (exactly 0 `minus` a)) (hull (exactly (-1)) (exactly 0))

-- Two's complement: no result needs more bits than the wider operand, and a
-- mask that is not negative bounds `band` on its own.
bitwise :: Name -> Range -> Range -> Range
bitwise g a b
  | g == "band", [m] <- masks = Range (At 0) m
  | g == "band", [m, n] <- masks = Range (At 0) (min m n)
  | otherwise = case (width a, width b) of
      (Just m, Just n) | bothPositive -> Range (At 0) (At (1 `shiftL` max m n - 1))
                       | otherwise -> Range (At (negate (1 `shiftL` max m n))) (At (1 `shiftL` max m n - 1))
      _ -> if bothPositive then from (At 0) else anyInt
  where
    masks = [highest r | r <- [a, b], lowest r >= At 0]
    bothPositive = length masks == 2
    width r = case (lowest r, highest r) of
      (At lo, At hi) -> Just (length (takeWhile (> 0) (iterate (`shiftR` 1) (max hi (negate lo - 1)))))
      _ -> Nothing

-- a << k is a times a power of two; past a few words it is as good as unbounded
shifted :: Range -> Range -> Range
shifted a k = case meet k (from (At 0)) of
  Range (At low) (At high) | high <= 256 -> a `times` Range (At (1 `shiftL` fromInteger low)) (At (1 `shiftL` fromInteger high))
  Empty -> Empty
  _ | a == exactly 0 -> a
    | otherwise -> hull (exactly 0) (Range (if lowest a < At 0 then Least else At 0) (if highest a > At 0 then Most else At 0))

-- a with bit k taken out: no larger, and only a negative one goes lower
cleared :: Range -> Range -> Range
cleared a k
  | Empty <- a = Empty
  | lowest a >= At 0 = Range (At 0) (highest a)
  | otherwise = hull a (a `minus` shifted (exactly 1) k)

-- a >> k is the floor of a over a power of two
shiftedDown :: Range -> Range -> Range
shiftedDown a k = case (a, meet k (from (At 0))) of
  (Range lo hi, Range (At low) _) -> Range (if lo < At 0 then down low lo else At 0) (if hi >= At 0 then down low hi else At (-1))
  _ -> Empty
  where
    down n end = case end of
      At x | n <= 256 -> At (x `shiftR` fromInteger n)
           | otherwise -> At (if x < 0 then -1 else 0)
      _ -> end

-- Path facts ----------------------------------------------------------------

-- | The scope in which `test` came out `yes`; Nothing where it cannot.
assume :: Context -> Bool -> Core -> Scope -> Maybe Scope
assume ctx = go (6 :: Int)
  where
    -- `depth` bounds how far a test is followed through names and predicates
    go depth yes test scope = case test of
      CVar x | Just meaning <- M.lookup x (sMeanings scope), depth > 0 -> go (depth - 1) yes meaning scope
      CMk 1 b [] -> if (b == 1) == yes then Just scope else Nothing
      CTagEq 1 b x -> go depth (if b == 1 then yes else not yes) x scope
      CRequireRep _ x -> go depth yes x scope
      CConvertRep _ x -> go depth yes x scope
      CRepOccurrence _ x -> go depth yes x scope
      CLet x a b -> leave x scope <$> go depth yes b (bind x (int (rangeIn ctx scope a)) (Just a) scope)
      CIf c a b -> either' (go depth True c scope >>= go depth yes a) (go depth False c scope >>= go depth yes b)
      CErr _ -> Nothing
      _ -> case spineOf test of
        (CVar "not", [x]) -> go depth (not yes) x scope
        (CVar g, [a, b])
          | g `elem` ["and", "and2"] -> if yes then both a b True else either' (go depth False a scope) (go depth True a scope >>= go depth False b)
          | g `elem` ["or", "or2"] -> if yes then either' (go depth True a scope) (go depth False a scope >>= go depth True b) else both a b False
          | Just order <- lookup (takeWhile (/= '#') g) orders -> compared (if yes then order else opposite order) a b scope
          where both x y want = go depth want x scope >>= go depth want y
        (CVar g, args)
          | depth > 0, M.notMember g (sValues scope), Just (params, body) <- M.lookup g (cProg ctx),
            length params == length args, S.null (M.findWithDefault S.empty g (cGroups ctx)) -> do
              let inside = Scope (M.fromList [(p, int (rangeIn ctx scope a)) | (p, a) <- zip params args]) M.empty
              learned <- go (depth - 1) yes body inside
              foldM (\s (p, a) -> restrict ctx (maybe anyInt rangeOf (M.lookup p (sValues learned))) a s) scope (zip params args)
        _ -> Just scope
    either' Nothing b = b
    either' a Nothing = a
    either' (Just a) (Just b) = Just a {sValues = M.intersectionWith join (sValues a) (sValues b)}
    leave x outer inner = inner
      { sValues = maybe (M.delete x) (M.insert x) (M.lookup x (sValues outer)) (sValues inner)
      , sMeanings = sMeanings outer }
    compared order a b scope = do
      let ra = rangeIn ctx scope a
          rb = rangeIn ctx scope b
          (forA, forB) = case order of
            Less -> (upTo (below (highest rb)), from (above (lowest ra)))
            AtMost -> (upTo (highest rb), from (lowest ra))
            More -> (from (above (lowest rb)), upTo (below (highest ra)))
            AtLeast -> (from (lowest rb), upTo (highest ra))
            Same -> (rb, ra)
            Other -> (ra `without` rb, rb `without` ra)
      restrict ctx forA a scope >>= restrict ctx forB b

data Order = Less | AtMost | More | AtLeast | Same | Other

orders :: [(Name, Order)]
orders = [("<", Less), ("<=", AtMost), (">", More), (">=", AtLeast), ("==", Same), ("!=", Other)]

opposite :: Order -> Order
opposite = \case Less -> AtLeast; AtMost -> More; More -> AtMost; AtLeast -> Less; Same -> Other; Other -> Same

-- a range that loses an end it is known to differ from
without :: Range -> Range -> Range
without (Range a b) (Range c d) | c == d = trimmed
  where trimmed | a == c && b == c = Empty
                | a == c = Range (above a) b
                | b == c = Range a (below b)
                | otherwise = Range a b
without r _ = r

-- | The scope with an expression's value known to lie in a range, and so the
-- names it was computed from; Nothing where no value does.
restrict :: Context -> Range -> Core -> Scope -> Maybe Scope
restrict ctx r e scope
  | Empty <- meet r (rangeIn ctx scope e) = Nothing
  | otherwise = case e of
      CVar x | Just v <- M.lookup x (sValues scope) ->
        let known = scope {sValues = M.insert x (narrow r v) (sValues scope)}
         in maybe (Just known) (\meaning -> restrict ctx r meaning known) (M.lookup x (sMeanings scope))
      CApp (CApp (CVar "+") a) b -> restrict ctx (r `minus` rangeIn ctx scope b) a scope >>= \s -> restrict ctx (r `minus` rangeIn ctx s a) b s
      CApp (CApp (CVar "-") a) b -> restrict ctx (r `plus` rangeIn ctx scope b) a scope >>= \s -> restrict ctx (rangeIn ctx s a `minus` r) b s
      CRequireRep _ x -> restrict ctx r x scope
      CConvertRep _ x -> restrict ctx r x scope
      CRepOccurrence _ x -> restrict ctx r x scope
      _ -> Just scope

-- an expression's range as far as it shows without reading another function
rangeIn :: Context -> Scope -> Core -> Range
rangeIn ctx scope = go
  where
    go e = case e of
      CInt n -> exactly n
      CVar x -> maybe anyInt rangeOf (M.lookup x (sValues scope))
      CProj i (CVar v) | Just Value {vParts = Just fields} <- M.lookup v (sValues scope), field : _ <- drop i fields -> rangeOf field
      CRequireRep _ x -> go x
      CConvertRep _ x -> go x
      CRepOccurrence _ x -> go x
      CApp {} | (CVar g, args) <- spineOf e, M.notMember g (sValues scope), M.notMember g (cProg ctx) ->
        let (v, _, _) = operate ctx g (map (int . go) args) in rangeOf v
      _ -> anyInt
