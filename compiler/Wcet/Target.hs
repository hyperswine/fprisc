-- Wcet.Target: a target's timing manifest, schema_version 1, as the `hdl`
-- library generates it for its RV32IMAC core (hyperswine/hdl,
-- boards/tangnano20k/rv32imac/timing.fpr; the rules are
-- docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, section 5).
--
-- The loader is strict. A manifest is a list of machine facts a bound is
-- built on, so a key this reader does not know, a formula it does not
-- implement, a row that disagrees with that formula, and an architecture
-- flag that would make instruction costs depend on each other are all
-- refusals: pricing such a target with these rules would print a number
-- that means nothing.
module Wcet.Target
  ( Target (..), Region (..), Refresh (..), Price (..), readTarget, priceAt, refreshed, refreshedLine, regionAt,
  ) where

import Control.Monad (forM, forM_, unless, when)
import Data.List (intercalate, nub, sort, (\\))
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import Data.Ratio (numerator, denominator, (%))
import Wcet.Json

data Target = Target
  { tgIsa :: String,
    tgCore :: String,
    tgBoard :: String,
    tgClockHz :: Integer,
    tgPeriodNs :: Rational,
    tgRegions :: [Region],
    tgPrices :: M.Map String InstructionClass, -- by mnemonic, as objdump -M no-aliases writes it
    tgFetches :: Form -> Integer,
    tgRefresh :: Maybe Refresh
  }

data Region = Region
  { rgName :: String, rgBase, rgSize :: Integer, rgRead, rgWrite, rgExecute :: Bool,
    rgReadCycles, rgWriteCycles :: Maybe Integer, rgRefreshes :: Bool }
  deriving (Eq, Show)

data Refresh = Refresh {rfInterval, rfStall :: Integer}
  deriving (Eq, Show)

data Form = Compressed | Aligned | Unaligned
  deriving (Eq, Ord, Show, Enum, Bounded)

data InstructionClass = InstructionClass
  { icName :: String, icMnemonics, icCompressed :: [String], icReads, icWrites, icDivide :: Integer, icDataRegions :: [String],
    icRows :: M.Map (String, Maybe String, Form) (Maybe Integer) }

-- cycles with no refresh stall, and how many of the bus transactions can
-- each be held up by one refresh
data Price = Price {prCycles, prStallable :: Integer}
  deriving (Eq, Show)

formKey :: Form -> String
formKey f = case f of Compressed -> "compressed"; Aligned -> "aligned_32"; Unaligned -> "unaligned_32"

readTarget :: String -> Either String Target
readTarget src = do
  json <- parse src
  -- the version first: another schema's keys are not this one's mistakes
  version <- field "schema_version" json >>= integer
  unless (version == 1) (Left ("schema_version " ++ show version ++ ": this fpr reads schema 1"))
  top <- fields ["schema_version", "generated_by", "target", "architecture", "memory_regions", "cycle_model", "instruction_classes", "dynamic_stalls"] json
  _ <- at "generated_by" (text (top "generated_by"))
  (isa, core, board, hz, period) <- at "target" (identity (top "target"))
  at "architecture" (architecture (top "architecture"))
  regions <- at "memory_regions" (list region (top "memory_regions") >>= distinct)
  (fetches, fixed, divide) <- at "cycle_model" (model (top "cycle_model"))
  classes <- at "instruction_classes" (list (instructionClass regions fetches fixed divide) (top "instruction_classes"))
  prices <- at "instruction_classes" (byMnemonic classes)
  refresh <- at "dynamic_stalls" (stalls regions (top "dynamic_stalls"))
  Right (Target isa core board hz period regions prices fetches refresh)

at :: String -> Either String a -> Either String a
at what = either (\e -> Left (what ++ ": " ++ e)) Right

identity :: Json -> Either String (String, String, String, Integer, Rational)
identity v = do
  f <- fields ["isa", "core", "board", "board_module", "scale", "clock_hz", "cycle_period_ns", "cycle_period_ns_fraction"] v
  isa <- text (f "isa"); core <- text (f "core"); board <- text (f "board")
  _ <- text (f "board_module"); _ <- natural (f "scale")
  hz <- natural (f "clock_hz")
  when (hz == 0) (Left "clock_hz is 0")
  period <- list natural (f "cycle_period_ns_fraction") >>= \ns -> case ns of
    [a, b] | b > 0 -> Right (a % b)
    _ -> Left "cycle_period_ns_fraction is not [numerator, denominator]"
  unless (period == 1000000000 % hz) (Left ("cycle_period_ns_fraction is not one clock at " ++ show hz ++ " Hz"))
  decimal <- rational (f "cycle_period_ns")
  unless (abs (decimal - period) < 1 % 1000) (Left "cycle_period_ns disagrees with cycle_period_ns_fraction")
  Right (isa, core, board, hz, period)

-- Adding instruction costs is only right on a machine where one
-- instruction's clocks do not depend on another's.
architecture :: Json -> Either String ()
architecture v = do
  f <- fields (map fst flags ++ ["cycle_counter", "retired_counter", "outstanding_bus_requests", "bus_masters"]) v
  forM_ flags $ \(k, why) -> do
    b <- at k (bool (f k))
    when b (Left (k ++ " is true: " ++ why))
  _ <- text (f "cycle_counter"); _ <- text (f "retired_counter")
  forM_ ["outstanding_bus_requests", "bus_masters"] $ \k -> do
    n <- at k (natural (f k))
    unless (n == 1) (Left (k ++ " is " ++ show n ++ ": a transaction's cost would depend on the others"))
  where
    flags = [("pipelined", "costs overlap"), ("cache", "costs depend on earlier accesses"), ("branch_predictor", "costs depend on earlier branches"),
             ("timing_anomalies", "the longest path need not be the slowest"), ("interrupts", "a handler's time is not bounded here")]

region :: Json -> Either String Region
region v = do
  f <- fields ["name", "device", "base", "base_hex", "size", "last_hex", "read", "write", "execute", "read_cycles", "write_cycles", "refresh_stalls"] v
  name <- text (f "name"); _ <- text (f "device"); _ <- text (f "base_hex"); _ <- text (f "last_hex")
  at name $ do
    r <- Region name <$> natural (f "base") <*> natural (f "size") <*> bool (f "read") <*> bool (f "write") <*> bool (f "execute")
      <*> orNull natural (f "read_cycles") <*> orNull natural (f "write_cycles") <*> bool (f "refresh_stalls")
    when (rgSize r == 0 || rgBase r + rgSize r > 2 ^ (32 :: Int)) (Left "the region is empty or leaves the address space")
    unless (isJust (rgReadCycles r) == (rgRead r || rgExecute r)) (Left "read_cycles disagrees with read and execute")
    unless (isJust (rgWriteCycles r) == rgWrite r) (Left "write_cycles disagrees with write")
    Right r

distinct :: [Region] -> Either String [Region]
distinct rs = do
  noRepeats "region" (map rgName rs)
  case [(a, b) | (i, a) <- zip [0 :: Int ..] rs, (j, b) <- zip [0 ..] rs, i < j, rgBase a < rgBase b + rgSize b, rgBase b < rgBase a + rgSize a] of
    (a, b) : _ -> Left (rgName a ++ " and " ++ rgName b ++ " overlap")
    [] -> Right rs

noRepeats :: String -> [String] -> Either String ()
noRepeats what xs = case xs \\ nub xs of
  x : _ -> Left (what ++ " " ++ x ++ " is listed twice")
  [] -> Right ()

-- The formula is compared as text: it is the meaning of every row.
model :: Json -> Either String (Form -> Integer, Integer, Integer)
model v = do
  f <- fields ["formula", "forms", "fetch_transactions", "transaction_cycles", "mcycle_delta", "decode", "execute", "retire", "divide_cycles", "independent_of"] v
  formula <- text (f "formula")
  unless (formula == "fetch_transactions[form] * code.read_cycles + decode + execute + data_reads * data.read_cycles + data_writes * data.write_cycles + divide_cycles + retire")
    (Left ("a formula this fpr does not implement: " ++ formula))
  _ <- fields (map formKey [minBound ..]) (f "forms")
  _ <- text (f "transaction_cycles"); _ <- text (f "mcycle_delta")
  fetch <- fields (map formKey [minBound ..]) (f "fetch_transactions")
  counts <- forM [minBound ..] (\form -> (,) form <$> natural (fetch (formKey form)))
  fixed <- sum <$> mapM (natural . f) ["decode", "execute", "retire"]
  divide <- natural (f "divide_cycles")
  free <- list text (f "independent_of")
  unless (sort free == ["branch outcome", "operand values", "previous instructions"]) (Left ("independent_of is " ++ intercalate ", " free))
  Right (\form -> maybe 0 id (lookup form counts), fixed, divide)

instructionClass :: [Region] -> (Form -> Integer) -> Integer -> Integer -> Json -> Either String InstructionClass
instructionClass regions fetches fixed divide v = do
  f <- fields ["name", "description", "mnemonics", "compressed_mnemonics", "data_reads", "data_writes", "divide_cycles", "data_regions", "cycles"] v
  name <- text (f "name"); _ <- text (f "description")
  at name $ do
    mnemonics <- list text (f "mnemonics"); compressed <- list text (f "compressed_mnemonics")
    reads' <- natural (f "data_reads"); writes <- natural (f "data_writes"); div' <- natural (f "divide_cycles")
    unless (div' `elem` [0, divide]) (Left "divide_cycles is neither 0 nor the model's")
    dataRegions <- list text (f "data_regions")
    noRepeats "data region" dataRegions
    let touches = reads' + writes > 0
        usable r = (reads' == 0 || rgRead r) && (writes == 0 || rgWrite r)
        expected = if touches then [rgName r | r <- regions, usable r] else []
    -- a region left out would be an access with no price
    unless (sort dataRegions == sort expected) (Left ("data_regions is " ++ show dataRegions ++ " where the regions such an access can reach are " ++ show expected))
    rows <- list row (f "cycles")
    noRepeats "row" [show (c, d) | (c, d, _) <- rows]
    let wanted = [(rgName c, d) | c <- regions, rgExecute c, d <- if touches then map Just dataRegions else [Nothing]]
        have = [(c, d) | (c, d, _) <- rows]
    unless (sort have == sort wanted) (Left ("the rows are for " ++ show have ++ ", not for every executable region and data region " ++ show wanted))
    let cells = [((c, d, form), n) | (c, d, cs) <- rows, (form, n) <- cs]
    forM_ cells $ \((c, d, form), n) -> do
      let cyclesOf g x = sum [k | r <- regions, rgName r == x, Just k <- [g r]]
          formulaValue = fetches form * cyclesOf rgReadCycles c + fixed + div'
            + maybe 0 (\x -> reads' * cyclesOf rgReadCycles x + writes * cyclesOf rgWriteCycles x) d
          has = form /= Compressed || not (null compressed)
      unless (n == (if has then Just formulaValue else Nothing)) $
        Left ("the " ++ formKey form ++ " cost from " ++ c ++ maybe "" (" to " ++) d ++ " is " ++ maybe "null" show n ++ " where the cycle model gives "
              ++ (if has then show formulaValue else "null"))
    Right (InstructionClass name mnemonics compressed reads' writes div' dataRegions (M.fromList cells))
  where
    row r = do
      g <- fields ("code" : "data" : map formKey [minBound ..]) r
      code <- text (g "code"); dat <- orNull text (g "data")
      cs <- forM [minBound ..] (\form -> (,) form <$> orNull natural (g (formKey form)))
      Right (code, dat, cs)

-- One class per mnemonic, except that a `_failed` class is the same
-- instruction doing less: the dearer one stands.
byMnemonic :: [InstructionClass] -> Either String (M.Map String InstructionClass)
byMnemonic classes = do
  noRepeats "class" (map icName classes)
  forM_ failed $ \(c, whole) -> unless (icCompressed c `isSubset` icCompressed whole && icMnemonics c `isSubset` icMnemonics whole
      && and [maybe True (\n -> all (maybe False (>= n)) [m | ((code', _, form'), m) <- M.toList (icRows whole), code' == code, form' == form]) cost
             | ((code, _, form), cost) <- M.toList (icRows c)]) $
    Left (icName c ++ " is not the cheaper case of " ++ icName whole)
  let pairs = [(m, c) | c <- classes, icName c `notElem` map (icName . fst) failed, m <- icMnemonics c ++ icCompressed c]
  noRepeats "mnemonic" (map fst pairs)
  Right (M.fromList pairs)
  where
    failed = [(c, whole) | c <- classes, whole <- classes, icName c == icName whole ++ "_failed"]
    isSubset xs ys = all (`elem` ys) xs

stalls :: [Region] -> Json -> Either String (Maybe Refresh)
stalls regions v = case v of
  Object [] | null refreshing -> Right Nothing
  _ -> do
    f <- fields ["sdram_refresh"] v
    g <- at "sdram_refresh" (fields ["regions", "interval_cycles", "max_stall_cycles", "stalls_per_refresh", "refreshes_in_window", "window_stall_bound", "wcet_bound"] (f "sdram_refresh"))
    names <- list text (g "regions")
    unless (sort names == sort refreshing) (Left ("the refreshing regions are " ++ show names ++ " here and " ++ show refreshing ++ " in memory_regions"))
    interval <- natural (g "interval_cycles"); stall <- natural (g "max_stall_cycles"); per <- natural (g "stalls_per_refresh")
    unless (per == 1) (Left "more than one stall per refresh")
    unless (stall < interval) (Left "a refresh stalls for its whole interval")
    forM_ formulas $ \(k, want) -> do
      t <- text (g k)
      unless (t == want) (Left (k ++ " is a rule this fpr does not implement: " ++ t))
    Right (Just (Refresh interval stall))
  where
    refreshing = [rgName r | r <- regions, rgRefreshes r]
    formulas =
      [ ("refreshes_in_window", "ceil((N + max_stall_cycles - 1) / interval_cycles) for any window of N consecutive cycles"),
        ("window_stall_bound", "min(sdram_transactions, refreshes_in_window(N)) * max_stall_cycles"),
        ("wcet_bound", "least T with T = C + window_stall_bound(T), iterating from T = C, where C sums the cycle_model counts") ]

-- ---- prices ---------------------------------------------------------------

regionAt :: Target -> Integer -> Maybe Region
regionAt t a = case [r | r <- tgRegions t, a >= rgBase r, a < rgBase r + rgSize r] of r : _ -> Just r; [] -> Nothing

-- The price of one instruction: its address, its size in bytes, its
-- mnemonic. The code region is the address's. Which region a load or store
-- reaches is not known from the instruction, so it costs the dearest one,
-- and counts as stallable if any of them refreshes.
priceAt :: Target -> Integer -> Int -> String -> Either String Price
priceAt t address size mnemonic = do
  c <- maybe (Left ("the manifest has no cost for the instruction " ++ mnemonic)) Right (M.lookup mnemonic (tgPrices t))
  code <- case regionAt t address of
    Just r | rgExecute r -> Right r
    _ -> Left "the code is outside the manifest's executable regions"
  let form | size == 2 = Compressed
           | address `mod` 4 == 0 = Aligned
           | otherwise = Unaligned
      options = [(d, n) | ((code', d, form'), Just n) <- M.toList (icRows c), code' == rgName code, form' == form]
      stallsIn name = or [rgRefreshes r | r <- tgRegions t, rgName r == name]
  when (null options) (Left ("the manifest has no " ++ formKey form ++ " cost for " ++ mnemonic))
  Right (Price (maximum (map snd options))
    ((if rgRefreshes code then tgFetches t form else 0) + (if any (maybe False stallsIn . fst) options then icReads c + icWrites c else 0)))

-- The least T with T = C + min(n, refreshes in T) * stall.
refreshed :: Target -> Price -> Integer
refreshed t (Price c n) = case tgRefresh t of
  Nothing -> c
  Just (Refresh interval stall) ->
    let next total = c + min n ((total + stall - 1 + interval - 1) `div` interval) * stall
        go total = let total' = next total in if total' == total then total else go total'
     in go c

-- For C = a + b*k and any n: a line A + B*k no refreshed bound exceeds.
-- T <= C + stall * (T + stall - 1 + interval - 1) / interval, so
-- T * (interval - stall) <= C * interval + stall * (stall + interval - 2).
refreshedLine :: Target -> Integer -> Integer -> (Integer, Integer)
refreshedLine t a b = case tgRefresh t of
  Nothing -> (a, b)
  Just (Refresh interval stall) ->
    (up ((a * interval + stall * (stall + interval - 2)) % (interval - stall)), up (b * interval % (interval - stall)))
  where up r = negate (negate (numerator r) `div` denominator r)
