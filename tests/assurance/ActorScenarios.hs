-- Intent: actor scenarios to play: random ones from a number, the same always; the
-- smaller ones to try when one has failed; and the text that actors/play.fpr reads.
module ActorScenarios (Kind (..), scenarioFor, tiny, smaller, wire) where

import Data.Bits (shiftR, xor)
import Data.Data (Data, cast, gmapQ, gmapQi, showConstr, toConstr)
import Data.List (intercalate)
import Data.Word (Word64)
import ActorModel

-- ---- chance -------------------------------------------------------------------------

newtype Gen a = Gen { runGen :: Word64 -> (a, Word64) }
instance Functor Gen where fmap f (Gen g) = Gen (\s -> let (a, s') = g s in (f a, s'))
instance Applicative Gen where { pure a = Gen ((,) a); Gen f <*> Gen g = Gen (\s -> let { (h, s') = f s; (a, s'') = g s' } in (h a, s'')) }
instance Monad Gen where Gen g >>= f = Gen (\s -> let (a, s') = g s in runGen (f a) s')

-- from 0 up to but not including n (splitmix64)
below :: Int -> Gen Int
below n = Gen (\s -> let s' = s + 0x9e3779b97f4a7c15 in (fromIntegral (mixed s' `mod` fromIntegral n), s'))
mixed :: Word64 -> Word64
mixed a = c `xor` (c `shiftR` 31)
  where
    b = (a `xor` (a `shiftR` 30)) * 0xbf58476d1ce4e5b9
    c = (b `xor` (b `shiftR` 27)) * 0x94d049bb133111eb

from' :: [a] -> Gen a
from' xs = (xs !!) <$> below (length xs)
-- one of these, each as often as its number says
often :: [(Int, Gen a)] -> Gen a
often choices = below (sum (map fst choices)) >>= pick choices
  where
    pick ((n, g) : rest) k = if k < n then g else pick rest (k - n)
    pick [] _ = error "often: nothing to choose from"
several' :: Int -> Int -> Gen a -> Gen [a]
several' low high g = below (high - low + 1) >>= \n -> sequence (replicate (low + n) g)

-- ---- scenarios of a kind ---------------------------------------------------------------

-- Free: anybody does anything. Service: some answer requests, the others ask. Crowd: more
-- senders than a mailbox has rings of its own. Full: more messages than there is room.
-- Endings: actors that stop each other, fail, and wait for each other's end.
data Kind = Free | Service | Crowd | Full | Endings deriving (Eq, Ord, Show, Enum, Bounded)

scenarioFor :: Kind -> Int -> Scenario
scenarioFor kind number = numbered (fst (runGen make (mixed (fromIntegral number * 8 + fromIntegral (fromEnum kind)))))
  where
    make = Scenario <$> case kind of
      Free -> below 3 >>= \n -> crew (2 + n) (\_ -> several' 1 5 (step (2 + n)))
      Service -> do
        servers <- (1 +) <$> below 2
        clients <- (1 +) <$> below 3
        let n = servers + clients
        -- the last client tells every server when it is done
        crew n (\i -> if i < servers
          then often [(5, pure [Serve]), (2, (++ [Serve]) <$> several' 1 2 (keeper n)), (2, (++) <$> several' 1 3 (keeper n) <*> several' 0 2 (pure Answer))]
          else (++ [Finish s | s <- [0 .. servers - 1], i == n - 1]) <$> several' 1 3 (asking servers n))
      Crowd -> do
        n <- (8 +) <$> below 3
        crew n (\i -> if i == 0
          then several' 6 14 (often [(6, pure (Take Forever)), (2, Take . Within <$> soon), (2, (`TakeFrom` Forever) . (1 +) <$> below (n - 1)), (1, pure Tidy)])
          else several' 1 2 (often [(5, pure (Tell 0 0)), (2, pure (TellSure 0 0)), (1, Work <$> work), (1, Stop . (1 +) <$> below (n - 1)), (1, pure (Call Plain 0 [] 0))]))
      Full -> do
        n <- (2 +) <$> below 2
        room <- (1 +) <$> below 20
        parts <- crew n (\i -> if i == 0
          then several' 2 12 (often [(5, Take . Within <$> soon), (3, pure (TakeFrom 1 (Within 5))), (2, Work <$> work), (1, pure Tidy), (1, pure Rest)])
          else several' 1 3 (often [(3, (\k -> Fill 0 k 0) . (4 +) <$> below 30), (3, pure (TellSure 0 0)), (1, pure (Tell 0 0)), (2, asking 1 n)]))
        pure [if i == (0 :: Int) then Part room steps else p | (i, p@(Part _ steps)) <- zip [0 ..] parts]
      Endings -> do
        n <- (2 +) <$> below 3
        crew n (\_ -> several' 1 5 (often [(3, Stop <$> below n), (1, pure (Fail 0)), (3, (`End` 20) <$> below n), (4, (`TakeFrom` Forever) <$> below n), (3, (`Tell` 0) <$> below n), (2, Work <$> work), (3, asking n n), (3, pure (Take (Within 20)))]))
    step n = often
      [ (5, Tell <$> below n <*> pure 0), (1, TellSure <$> below n <*> pure 0), (1, (\i k -> Fill i k 0) <$> below n <*> ((1 +) <$> below 9))
      , (3, Take <$> wait), (3, TakeFrom <$> below n <*> wait), (5, asking n n), (1, pure (Side 0 0)), (1, pure Answer), (1, Hand <$> below n <*> hops n)
      , (1, Stop <$> below n), (1, pure (Fail 0)), (1, (`End` 20) <$> below n), (1, pure Rest), (1, Work <$> work), (1, pure Tidy), (1, pure Serve), (2, Finish <$> below n) ]
    work = from' [10, 300, 5000]
    asking servers n = often [(7, one servers n), (1, together 0 3 servers n)]
    keeper n = often [(4, pure (Take Forever)), (1, Take . Within <$> soon), (3, pure Answer), (2, Hand <$> below n <*> hops n), (1, pure Tidy)]

crew :: Int -> (Int -> Gen [Step]) -> Gen [Part]
crew n steps = mapM (\i -> Part <$> often [(5, pure 0), (2, (1 +) <$> below 9)] <*> steps i) [0 .. n - 1]
wait :: Gen Wait
wait = often [(1, pure Forever), (2, pure Glance), (4, Within <$> soon)]
soon :: Gen Int
soon = from' [1, 5, 20, 60]

-- a request to one of the first actors, and to several of them at once
one :: Int -> Int -> Gen Step
one servers n = (\how i way -> Call how i way 0) <$> how' <*> below servers <*> hops n
  where
    how' = often [(4, pure Plain), (2, pure Sure), (3, Until <$> brief), (3, Relay <$> brief), (3, Via <$> brief)]
    brief = from' [0, 2, 10, 80]
together :: Int -> Int -> Int -> Int -> Gen Step
together low high servers n = (\ms them way -> CallAll ms them way 0) <$> from' [0, 5, 50] <*> several' low high (below servers) <*> hops n
hops :: Int -> Gen [Hop]
hops n = often [(5, pure []), (5, several' 1 2 (hop n)), (1, several' 3 5 (hop n))]
hop :: Int -> Gen Hop
hop n = often [(4, pure (First 0)), (3, Pass <$> below n), (2, pure Keep), (1, pure Drop), (2, pure Aside), (1, pure Boom)]

-- Scenarios that are small enough to have every outcome enumerated. They are full of
-- what makes a search for one outcome go wrong: requests that look alike, a mailbox
-- found empty or full, an actor stopped halfway, a request that goes round in a ring.
tiny :: Int -> Scenario
tiny number = numbered (fst (runGen make (mixed (fromIntegral number * 8 + 7))))
  where
    make = do
      n <- (2 +) <$> below 2
      Scenario <$> crew n (\_ -> several' 1 4 (often
        [ (6, pure (Take Forever)), (3, Take <$> wait), (2, (`TakeFrom` Forever) <$> below n), (1, TakeFrom <$> below n <*> wait), (3, one n n), (3, together 2 2 n n)
        , (2, (`Tell` 0) <$> below n), (1, (\i k -> Fill i k 0) <$> below n <*> ((7 +) <$> below 3)), (2, pure Answer), (1, Hand <$> below n <*> hops n)
        , (2, Stop <$> below n), (1, (`End` 20) <$> below n), (1, Finish <$> below n), (1, pure (Side 0 0)) ]))

-- Every message, request and failure with a number of its own, so that a lost, a doubled
-- and a mistaken one can all be told from a right one.
numbered :: Scenario -> Scenario
numbered (Scenario parts) = Scenario (go 1 parts)
  where
    go _ [] = []
    go n (Part room steps : more) = let (n', steps') = across step n steps in Part room steps' : go n' more
    across f n (x : xs) = let { (n', y) = f n x; (n'', ys) = across f n' xs } in (n'', y : ys)
    across _ n [] = (n, [])
    step n s = case s of
      Tell i _ -> (n + 1, Tell i n)
      TellSure i _ -> (n + 1, TellSure i n)
      Fill i k _ -> (n + k, Fill i k n)
      Call how i way _ -> let (n', way') = across hop (n + 1) way in (n', Call how i way' n)
      CallAll ms them way _ -> let (n', way') = across hop (n + 1) way in (n', CallAll ms them way' n)
      Side _ _ -> (n + 2, Side n (n + 1))
      Hand i way -> let (n', way') = across hop n way in (n', Hand i way')
      Fail _ -> (n + 1, Fail n)
      _ -> (n, s)
    hop n h = case h of { First _ -> (n + 1, First n); _ -> (n, h) }

-- ---- smaller ones --------------------------------------------------------------------------

-- What a scenario can be cut down to, the biggest cuts first.
smaller :: Scenario -> [Scenario]
smaller (Scenario parts) =
  [Scenario (without i) | i <- [0 .. length parts - 1], length parts > 1]
    ++ [Scenario (put i (Part room steps')) | (i, Part room steps) <- zip [0 ..] parts, steps' <- lists simpler steps]
    ++ [Scenario (put i (Part room' steps)) | (i, Part room steps) <- zip [0 ..] parts, room' <- [0, 8], room' < room]
  where
    put i p = take i parts ++ [p] ++ drop (i + 1) parts
    without i = [Part room (concatMap (away i) steps) | (k, Part room steps) <- zip [0 ..] parts, k /= i]
    -- a step that names actor i goes with it, and the later ones move up
    away i s = case s of
      Tell k n -> [Tell (up k) n | k /= i]
      TellSure k n -> [TellSure (up k) n | k /= i]
      Fill k c n -> [Fill (up k) c n | k /= i]
      TakeFrom k w -> [TakeFrom (up k) w | k /= i]
      Call how k way n -> [Call how (up k) (hops way) n | k /= i]
      CallAll ms them way n -> [CallAll ms [up k | k <- them, k /= i] (hops way) n]
      Hand k way -> [Hand (up k) (hops way) | k /= i]
      Stop k -> [Stop (up k) | k /= i]
      End k ms -> [End (up k) ms | k /= i]
      Finish k -> [Finish (up k) | k /= i]
      _ -> [s]
      where
        up k = if k > i then k - 1 else k
        hops way = [case h of { Pass k -> Pass (up k); _ -> h } | h <- way, h /= Pass i]
    simpler s = case s of
      TellSure i n -> [Tell i n]
      Fill i k n -> [Fill i k' n | k' <- [k `div` 2, k - 1], k' > 0] ++ [Tell i n | k == 1]
      Call how i way n -> [Call Plain i way n | how /= Plain] ++ [Call how i way' n | way' <- lists (const []) way]
      CallAll ms them way n -> [Call (Relay ms) i way n | [i] <- [them]] ++ [CallAll ms them' way n | them' <- lists (const []) them] ++ [CallAll ms them way' n | way' <- lists (const []) way]
      Hand i way -> [Hand i way' | way' <- lists (const []) way]
      Work n | n > 10 -> [Work (n `div` 10)]
      _ -> []

-- a list with a part left out, or with one element made simpler
lists :: (a -> [a]) -> [a] -> [[a]]
lists simpler xs = [take i xs ++ drop (i + k) xs | k <- takeWhile (> 0) (iterate (`div` 2) (length xs)), i <- [0, k .. length xs - 1]]
  ++ [take i xs ++ [x'] ++ drop (i + 1) xs | (i, x) <- zip [0 ..] xs, x' <- simpler x]

-- ---- the player's input ------------------------------------------------------------------------

-- as std/json writes a declared type: a constructor is the list of its name and fields
wire :: Data a => a -> String
wire x
  | Just n <- cast x = show (n :: Int)
  | name `elem` ["(:)", "[]"] = "[" ++ intercalate "," (elements x) ++ "]"
  | otherwise = "[" ++ intercalate "," (show name : gmapQ wire x) ++ "]"
  where
    name = showConstr (toConstr x)
    elements :: Data b => b -> [String]
    elements l = if showConstr (toConstr l) == "(:)" then gmapQi 0 wire l : gmapQi 1 elements l else []
