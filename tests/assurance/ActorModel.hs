{-# LANGUAGE DeriveDataTypeable #-}
-- Intent: what the contract allows when actors talk through std/typedactor, as a
-- small machine of its own. It is written from docs/2026-11-26-V1-SEMANTICS.md §10
-- and the comments of the library, never from the runtime, so that one mistake
-- cannot be made in both. An actor scenario has many right outcomes: `judge` says
-- whether what the actors saw is one of them.
module ActorModel
  ( Hop (..), Wait (..), How (..), Step (..), Part (..), Scenario (..)
  , Host (..), Verdict (..), judge, outcomes
  ) where

import Data.Data (Data)
import Data.List (foldl', intercalate, isPrefixOf, isSuffixOf)
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust, isNothing, listToMaybe)
import qualified Data.Set as Set
import Text.Read (readMaybe)

-- ---- scenarios ----------------------------------------------------------------
-- The same declarations as in actors/play.fpr, which says what each one does.

data Hop = First Int | Pass Int | Keep | Drop | Aside | Boom deriving (Eq, Ord, Show, Read, Data)
data Wait = Forever | Glance | Within Int deriving (Eq, Ord, Show, Read, Data)
data How = Plain | Sure | Until Int | Relay Int | Via Int deriving (Eq, Ord, Show, Read, Data)
data Step = Tell Int Int | TellSure Int Int | Fill Int Int Int | Take Wait | TakeFrom Int Wait
  | Call How Int [Hop] Int | CallAll Int [Int] [Hop] Int | Side Int Int | Answer | Hand Int [Hop]
  | Stop Int | Fail Int | End Int Int | Rest | Work Int | Tidy | Serve | Finish Int
  deriving (Eq, Ord, Show, Read, Data)
data Part = Part Int [Step] deriving (Eq, Ord, Show, Read, Data)
newtype Scenario = Scenario [Part] deriving (Eq, Ord, Show, Read, Data)

-- what a host may do that another does not
data Host = Host
  { several :: Bool  -- more than one core: a stopped actor goes on until its core lets go
  , bounded :: Bool  -- a mailbox can be full (Sol's cannot)
  }

-- ---- the machine -----------------------------------------------------------------

-- a request: its number, and which one of a callEachWithin it is
type Ticket = (Int, Int)
-- who sends or holds a request: an actor of the scenario, or one that the library
-- starts for request n
data Who = Cast Int | Aide Int deriving (Eq, Ord, Show)
data Letter = N Int | R [Hop] Int Ticket | Over deriving (Eq, Ord, Show)
data Life = Lives | Stopped | Gone String deriving (Eq, Ord, Show)

data Actor = Actor { life :: Life, todo :: [Act], keeps :: [(Int, Ticket)] } deriving (Eq, Ord, Show)
data Act
  = Do Step
  | Says String
  | Holds [Hop] Int Ticket              -- a request in hand: what is left to do, who asked
  | Notes Who Ticket                      -- it has sent the request on, and tells the caller who has it
  | Fills Int [Int] Int                   -- to whom, what is left, how many were taken
  | Waits Ticket Bool                     -- for the answer; whether there is a deadline
  | Asks Int [(Int, Int)] [Hop] Int       -- callEachWithin: the ones still to be asked
  | Hears Ticket                          -- what the helper of a callWithin says
  | Gathers Int Int                       -- what so many helpers of request n say
  | Aided Int                             -- the answer of the actor that `T.aside` started, whose word is here
  deriving (Eq, Ord, Show)

-- `notes`: who told the caller that it has passed the request on, and to whom
data Request = Request { asked :: Who, notes :: [(Who, Who)], answer :: Maybe (Who, Int), asker :: Asker } deriving (Eq, Ord, Show)
-- who waits for the answer: the caller itself, a helper that `callWithin` starts, or
-- a session's, which ends with the call
data Asker = Itself Int | Helper Int Helper | Line Int Bool deriving (Eq, Ord, Show)
-- (`unheard` where its word was refused: the caller learns that from its end)
data Helper = Watches | Told String | Ended String deriving (Eq, Ord, Show)

data World = World
  { cast :: Map.Map Int Actor
  , mail :: Map.Map (Int, Who) [Letter]      -- to whom, from whom; the oldest first
  , calls :: Map.Map Ticket Request
  , aides :: Map.Map Ticket (Who, Int)        -- who was told to answer, and with what
  , senders :: Map.Map Int (Set.Set Who)
  } deriving (Eq, Ord, Show)

data Rules = Rules
  { host :: Host
  , rooms :: Map.Map Int Int
  , stoppable :: Set.Set Int   -- the actors that one may stop
  , roomy :: Set.Set Int       -- the actors whose mailbox can never be full
  , named :: Set.Set Int       -- the actors whose end another one could notice
  , finishes :: Map.Map Int Int -- how many `Over`s an actor may get
  , origin :: Map.Map Int Int  -- which actor's step sends a number; an actor's go up
  , alike :: Set.Set Int       -- the requests that several actors get at once, and what those tell the asker
  }

-- One thing that happens: who does it, what an actor says at it, and what of it
-- somebody else could notice.
data Move = Move { mover :: Mover, word :: Maybe String, deed :: Deed, leads :: World }
data Mover = ActorOf Int | HelperOf Ticket | AideOf Ticket deriving (Eq, Ord)
data Deed
  = Apart            -- nothing
  | Takes Letter     -- there is room again in its own mailbox
  | Posts Int Letter -- a letter for that actor
  | Offers Int Letter -- the same, where it may as well never have been sent
  | Answers Ticket
  | Entrusts Ticket  -- the caller is told who has its request now
  | Ends
  | Parts            -- something else, or a choice that is still open

-- an actor's name says it all in an answer: request n answered by actor i
answerOf :: Int -> Int -> Int
answerOf n i = 10 * n + i

begin :: Host -> Scenario -> (Rules, World)
begin h (Scenario parts) =
  ( Rules h sizes (Set.fromList [k | Stop k <- steps]) (Set.fromList [k | (k, room) <- Map.toList sizes, not (bounded h) || sum (map (letters k) steps) < room])
      (Set.fromList (concat [names i step | (i, Part _ own) <- parts', step <- own])) (Map.fromListWith (+) [(k, 1) | Finish k <- steps])
      (Map.fromList [(n, i) | (i, Part _ own) <- parts', step <- own, n <- told step]) (Set.fromList (concat [n : [k | First k <- way] | CallAll _ (_ : _ : _) way n <- steps]))
  , World (Map.fromList [(i, Actor Lives (map Do own) []) | (i, Part _ own) <- parts']) Map.empty Map.empty Map.empty Map.empty )
  where
    parts' = zip [0 ..] parts
    steps = concat [own | Part _ own <- parts]
    sizes = Map.fromList [(i, if n == 0 then 64 else until (>= n) (* 2) 8) | (i, Part n _) <- parts']
    -- how many letters and answers a step can bring actor k at most
    letters k step = case step of
      Tell i _ -> one i
      TellSure i _ -> one i
      Finish i -> one i
      Fill i n _ -> n * one i
      Call _ i way _ -> one i + along way
      CallAll _ them way _ -> sum (map one them) + length them * along way
      Hand i way -> one i + along way
      Side _ _ -> 1
      _ -> 0
      where
        one i = if i == k then 1 else 0
        along way = 1 + sum [case hop of { First _ -> 1; Pass i -> one i; _ -> 0 } | hop <- way]
    told step = case step of { Tell _ n -> [n]; TellSure _ n -> [n]; Fill _ k n -> [n .. n + k - 1]; _ -> [] }
    names i step = case step of
      Tell k _ -> others [k]
      TellSure k _ -> others [k]
      Finish k -> others [k]
      Fill k _ _ -> others [k]
      TakeFrom k _ -> others [k]
      End k _ -> others [k]
      Stop k -> others [k]
      Call how k way _ -> others (k : passes way) ++ [i | not (patient how)]
      CallAll _ them way _ -> others (them ++ passes way)
      Hand k way -> others (k : passes way)
      _ -> []
      where others = filter (/= i)
    passes way = [k | Pass k <- way]
    -- it waits until nobody can answer any more, so nobody looks for it afterwards
    patient how = case how of { Plain -> True; Sure -> True; Relay _ -> True; _ -> False }

-- What can happen next, by who does it.
next :: Rules -> World -> [[Move]]
next rules w = filter (not . null)
  ([[Move (ActorOf i) said d w' | (said, d, w') <- moves rules i a w] | (i, a) <- Map.toList (cast w)]
    ++ [[Move (HelperOf t) Nothing d w' | (d, w') <- helps rules t c w] | (t, c) <- Map.toList (calls w)]
    ++ [[Move (AideOf t) Nothing d w' | (d, w') <- aided t who v] | (t, (who, v)) <- Map.toList (aides w)])
  where
    -- it waits for room, and has nobody to answer when the caller has ended
    aided t who v = [(d, w' { aides = Map.delete t (aides w') }) | (why, d, w') <- respond rules who t v w, why /= "Err mailbox full"]

moves :: Rules -> Int -> Actor -> World -> [(Maybe String, Deed, World)]
moves rules me a w = case life a of
  Gone _ -> []
  Stopped -> (Nothing, Ends, ends "killed") : goesOn
  Lives -> goesOn
  where
    h = host rules
    -- one that was stopped ends for that reason, whatever it still does
    ends why = w { cast = Map.insert me (Actor (Gone (if life a == Stopped then "killed" else why)) [] []) (cast w) }
    goesOn = case todo a of
      [] -> [(Nothing, Ends, ends "")]
      act : rest -> does act rest

    -- the world with this actor's list of things to do replaced
    then' acts v = v { cast = Map.adjust (\b -> b { todo = acts }) me (cast v) }
    skips d rest v = (Nothing, d, then' rest v)
    -- An effect and the word about it are two events only where a stop can come between.
    say d s rest v
      | me `Set.member` stoppable rules = (Nothing, d, then' (Says s : rest) v)
      | otherwise = (Just s, d, then' rest v)
    keep k v = v { cast = Map.adjust (\b -> b { keeps = k (keeps b) }) me (cast v) }
    sends = post rules (Cast me)

    does act rest = case act of
      Says s -> [(Just s, Apart, then' rest w)]
      Do step -> script step rest
      Fills _ [] taken -> [say Apart ("sent " ++ show taken) rest w]
      Fills to (n : more) taken -> [skips d (Fills to more (if null why then taken + 1 else taken) : rest) v | (why, d, v) <- sends to (N n) w]
      Holds way from t -> request way from t rest
      Notes to t -> [skips (Entrusts t) rest w { calls = Map.adjust (\c -> c { notes = notes c ++ [(Cast me, to)] }) t (calls w) }]
      Waits t limited ->
        [say Apart r rest (closed t w) | r <- awaited t w] ++ [say (shuts t) late rest (closed t w) | limited]
      Asks ms ((j, k) : more) way n ->
        let go d v = skips d (Asks ms more way n : rest) v { calls = Map.insert (n, j) (Request (Cast k) [] Nothing (Helper me Watches)) (calls v) }
            letter = R way me (n, j)
        in go Apart w : [go (Offers k letter) v | ms > 0, ("", _, v) <- sends k letter w]
      Asks _ [] _ _ -> [skips Apart rest w]
      Hears t -> [say Apart r rest w | Just r <- [told t]]
      Gathers n k -> [say Apart (together answers) rest w | Just answers <- [mapM (\j -> told (n, j)) [0 .. k - 1]]]
      Aided n -> say Apart ("Ok " ++ show n) rest w : unaided n rest

    -- what a helper says
    told t = case asker (calls w Map.! t) of
      Helper _ (Told s) | s /= unheard -> Just s
      Helper _ (Ended s) -> Just s
      _ -> Nothing
    unaided n rest = [say Parts "Err dead actor" rest w | shut rules n me w]
    -- a session that ends unanswered is a caller that is gone
    shuts t = case calls w Map.! t of { Request { asker = Line _ _, answer = Nothing } -> Parts; _ -> Apart }

    script step rest = case step of
      Tell to n -> [say d (result why) rest v | (why, d, v) <- sends to (N n) w]
      Finish to -> [say d (result why) rest v | (why, d, v) <- sends to Over w]
      TellSure to n -> [say d (result why) rest v | (why, d, v) <- sends to (N n) w, why /= full]
      Fill to k n -> [skips Apart (Fills to [n .. n + k - 1] 0 : rest) w]
      Take wait -> [v | from <- waiting, v <- hears from rest] ++ [say Apart "-" rest w | wait /= Forever, null waiting]
      Serve -> [v | from <- waiting, v <- case snd (pop from) of
                  Over -> hears from rest
                  _ -> hears from (Do Serve : rest)]
      TakeFrom from wait
        | not (null (queue (Cast from))) -> hears (Cast from) rest
        | Gone why <- lifeOf from w -> [say Apart (dead why) rest w]
        | Glance <- wait -> [say Apart "empty" rest w]
        | Within _ <- wait -> [say Apart "deadline" rest w]
        | otherwise -> []
      End who _
        | not (null (queue (Cast who))) -> [let (v, letter) = pop (Cast who) in skips (Takes letter) (Do step : rest) v]
        | Gone _ <- lifeOf who w -> [say Apart "True" rest w]
        -- what comes later from there is not dropped any more
        | otherwise -> [say Parts "False" rest w]
      Call how to way n ->
        let t = (n, 0)
            asks act who v = then' (act : rest) v { calls = Map.insert t (Request (Cast to) [] Nothing who) (calls v) }
            sent = sends to (R way me t) w
            refused why d v = say d ("Err " ++ why) rest v
            early = say Apart "Err deadline exceeded before admission" rest w
            plain act who = [if null why then (Nothing, d, asks act who v) else refused why d v | (why, d, v) <- sent]
            sure act who = [if null why then (Nothing, d, asks act who v) else refused why d v | (why, d, v) <- sent, why /= full]
        in case how of
          Plain -> plain (Waits t False) (Itself me)
          Sure -> sure (Waits t False) (Itself me)
          Until ms -> early : (if ms > 0 then plain (Waits t True) (Itself me) else [])
          Relay ms -> early : (if ms > 0 then sure (Hears t) (Helper me Watches) else [])
          Via ms -> early : (if ms > 0 then sure (Waits t True) (Line me True) else [])
      CallAll ms them way n -> [skips Apart (Asks ms (zip [0 ..] them) way n : Gathers n (length them) : rest) w]
      -- The new actor's word is queued before its answer comes, if there is room for it.
      -- One event, where nothing can come between the two.
      Side k n
        | me `Set.member` roomy rules, me `Set.notMember` stoppable rules -> [say d ("Ok " ++ show n) rest v | (_, d, v) <- word']
        | otherwise -> [skips d (Aided n : rest) v | ("", d, v) <- word'] ++ unaided n rest
        where word' = post rules (Aide n) me (N k) w
      Answer -> case keeps a of
        [] -> [skips Apart rest w]
        (_, t) : more -> [say d ("answered " ++ show (fst t) ++ ": " ++ r) rest (keep (const more) v) | (r, d, v) <- respond rules (Cast me) t (answerOf (fst t) me) w]
      Hand to way -> case keeps a of
        [] -> [skips Apart rest w]
        (from, t) : more -> [(said, d, keep (const more) v) | (said, d, v) <- request (Pass to : way) from t rest]
      Stop who
        | who == me -> [(Nothing, Ends, ends "killed")]
        | lifeOf who w == Lives -> [skips Parts rest w { cast = Map.adjust stopped who (cast w) }]
        | otherwise -> [skips Apart rest w]
      Fail n -> [(Nothing, Ends, ends ("failed " ++ show n))]
      Rest -> [skips Apart rest w]
      Work _ -> [skips Apart rest w]
      Tidy -> [skips Apart rest w]
    stopped b = if several h then b { life = Stopped } else Actor (Gone "killed") [] []

    -- the actors that have a message here, and the oldest one of each
    waiting = waitingFor me w
    queue from = Map.findWithDefault [] (me, from) (mail w)
    pop from = case queue from of
      m : more -> (w { mail = if null more then Map.delete (me, from) (mail w) else Map.insert (me, from) more (mail w) }, m)
      [] -> error "nothing to take"
    hears from rest = case pop from of
      (v, N n) -> [say (Takes (N n)) (show n) rest v]
      (v, Over) -> [say (Takes Over) "done" rest v]
      (v, letter@(R way from' t)) -> [skips (Takes letter) (Holds way from' t : rest) v]

    -- a request in hand
    request way from t rest = case way of
      [] -> [say d ("asked " ++ n ++ ": " ++ r) rest v | (r, d, v) <- respond rules (Cast me) t (answerOf (fst t) me) w]
      First k : more -> [skips d (Holds more from t : rest) v | (_, d, v) <- sends from (N k) w]
      -- The one that gets it has it before the caller is told so: a stop in between
      -- leaves the caller to hear of this one's end, and the other answers nobody.
      Pass to : more -> [skips d (Notes (Cast to) t : Says ("passed " ++ n) : rest) v | (why, d, v) <- sends to (R more from t) w, why /= full]
      Aside : _ -> [skips Apart (Notes (Aide (fst t)) t : Says ("aside " ++ n) : rest) w { aides = Map.insert t (Aide (fst t), answerOf (fst t) me) (aides w) }]
      Keep : _ -> [say Apart ("kept " ++ n) rest (keep (++ [(from, t)]) w)]
      Drop : _ -> [say Apart ("dropped " ++ n) rest w]
      Boom : _ -> [(Nothing, Ends, ends ("asked " ++ n))]
      where n = show (fst t)

full, late, unheard :: String
full = "mailbox full"
late = "Err deadline exceeded (outcome unknown)"
unheard = "Err mailbox full (outcome unknown)"

result, dead :: String -> String
result why = if null why then "Ok ()" else "Err " ++ why
dead why = if null why then "dead actor" else "dead actor: " ++ why

lifeOf :: Int -> World -> Life
lifeOf i w = life (cast w Map.! i)
waitingFor :: Int -> World -> [Who]
waitingFor i w = [from | ((to, from), _ : _) <- Map.toList (mail w), to == i]

-- A message on its way into a mailbox: the reasons `send` may give ("" for Ok), and the
-- world after it. An actor that was stopped takes no more, though it may still run.
post :: Rules -> Who -> Int -> Letter -> World -> [(String, Deed, World)]
post rules from to letter w
  | lifeOf to w /= Lives = [("dead actor", Apart, w)]
  | otherwise = [("", Posts to letter, v) | unread < rooms rules Map.! to || not (bounded (host rules))] ++ [(full, Parts, w) | tight rules from to w]
  where
    unread = length (Map.findWithDefault [] (to, from) (mail w))
    v = w { mail = Map.insertWith (flip (++)) (to, from) [letter] (mail w), senders = Map.insertWith Set.union to (Set.singleton from) (senders w) }

-- Can this mailbox be full for this sender? Certainly when so many of its messages wait
-- there. Earlier than that when its answers wait there too, or when it shares a ring:
-- seven senders have one of their own, and the first of them is always `home`.
tight :: Rules -> Who -> Int -> World -> Bool
tight rules from to w = to `Set.notMember` roomy rules && (unread + answers >= room || Set.size (Set.insert from known) >= 7 && everything >= room)
  where
    room = rooms rules Map.! to
    known = Map.findWithDefault Set.empty to (senders w)
    unread = length (Map.findWithDefault [] (to, from) (mail w))
    heard = [by | c@Request { asker = Itself k } <- Map.elems (calls w), k == to, by <- map fst (notes c) ++ [by | Just (by, _) <- [answer c]]]
    answers = length (filter (== from) heard)
    everything = sum [length q | ((k, _), q) <- Map.toList (mail w), k == to] + length heard

-- Is the word of an actor that the library started for request n refused? It is a sender
-- of its own, and may find no room. And a stopped actor takes nothing at all: while its
-- core has not let go of it, it hears that such a one has ended without a word.
shut :: Rules -> Int -> Int -> World -> Bool
shut rules n me w = lifeOf me w /= Lives || tight rules (Aide n) me w

-- The answer to a request, from the one that holds it: what `reply` says of it.
respond :: Rules -> Who -> Ticket -> Int -> World -> [(String, Deed, World)]
respond rules by t v w =
  [if there then ("Ok ()", Answers t, w') else ("Err dead actor", Apart, w) | there <- hearing t w]
    ++ [("Err mailbox full", Parts, w) | Itself k <- [asker (calls w Map.! t)], lifeOf k w == Lives, tight rules by k w]
  where w' = w { calls = Map.adjust (\c -> c { answer = Just (by, v) }) t (calls w) }

-- Does the one that waits for the answer to a request still take messages?
hearing :: Ticket -> World -> [Bool]
hearing t w = case asker (calls w Map.! t) of
  Itself k -> [lifeOf k w == Lives]
  Helper _ (Ended _) -> [False]
  Helper _ _ -> [True]
  Line k open -> if not open then [False] else if lifeOf k w == Lives then [True] else [True, False]

-- What a call hears without a deadline: the answer from the actor that has the request,
-- as far as the caller has been told, or that one's end. An answer that was given comes
-- before the end of the one that gave it.
awaited :: Ticket -> World -> [String]
awaited t w = case (holder (asked c) (notes c), answer c) of
  (who, Just (by, v)) | who == by -> ["Ok " ++ show v]
  (Cast k, _) | Gone why <- lifeOf k w -> ["Err " ++ dead why]
  _ -> []
  where
    c = calls w Map.! t
    holder who told = case break ((== who) . fst) told of
      (before, (_, to) : after) -> holder to (before ++ after)
      _ -> who

-- a session ends with its call
closed :: Ticket -> World -> World
closed t w = w { calls = Map.adjust shut t (calls w) }
  where shut c = case asker c of { Line k _ -> c { asker = Line k False }; _ -> c }

-- the helper of a callWithin: it waits, tells the caller, and ends
helps :: Rules -> Ticket -> Request -> World -> [(Deed, World)]
helps rules t c w = case asker c of
  Helper k Watches -> [(Apart, to (Helper k (Told s))) | s <- [s | lifeOf k w == Lives, s <- late : awaited t w] ++ [unheard | shut rules (fst t) k w]]
  Helper k (Told s) -> [(if isJust (answer c) then Apart else Parts, to (Helper k (Ended s)))]
  _ -> []
  where to who = w { calls = Map.insert t c { asker = who } (calls w) }

-- callEachWithin: every answer in order, or the first reason why there is none
together :: [String] -> String
together answers = case filter ("Err " `isPrefixOf`) answers of
  why : _ -> why
  [] -> "Ok [" ++ intercalate ", " (map (drop 3) answers) ++ "]"

-- ---- questions -------------------------------------------------------------------------

data Verdict = Allowed | Forbidden | Undecided deriving (Eq, Show)

-- Is this what the contract allows? For each actor what it said, and as the last word
-- how it ended, or "stuck" when it had not ended although nobody could go on. After
-- `limit` steps without an answer it is undecided.
--
-- It looks for an order of events in which everybody says exactly that. An order that it
-- finds is one of the machine's, so what is done to find it sooner can cause a false
-- alarm and never hide a fault; the self-test compares it with `outcomes`. Three things
-- are done. A state in which somebody can no longer say what it said is left at once
-- (`fits`). An event that has to come, and comes to the same whenever it does, is not
-- tried against all the others (`settled`): what its actor could do instead counts too,
-- also what it could only do later. A helper goes on when somebody can tell (`matters`).
-- And which letters lie unread for good is forgotten (`unread`).
judge :: Host -> Int -> Scenario -> [[String]] -> Verdict
judge h limit scenario seen
  | any null seen || length seen /= Map.size (cast world) = Forbidden
  | otherwise = go (0 :: Int) Set.empty [(world, Map.fromList (zip [0 ..] (map init seen)))]
  where
    (rules, world) = begin h scenario
    fates = Map.fromList (zip [0 ..] (map last seen))
    fated i whys = fates Map.! i `elem` whys
    killed = dead "killed"

    go _ _ [] = Forbidden
    go n visited ((w, left) : more)
      | all null left && over w (null after) = Allowed
      | n >= limit = Undecided
      | there : _ <- [now g | g <- groups, all (\(m, _, fit) -> fit == Now && settled w left m) g] = go (n + 1) visited (there ++ more)
      | key `Set.member` visited = go n visited more
      | otherwise = go (n + 1) (Set.insert key visited) (concatMap now (if null due then groups else due) ++ more)
      where
        key = (w, Map.map length left)
        after = next rules w
        groups = filter (not . null) [[(m, (unread m l, l), fit) | m <- ms, Just l <- [heard m left], fit <- [fits m l], fit /= Never] | ms <- after]
        due = [g | g@((m, _, _) : _) <- groups, not (null (now g)), matters w left (mover m)]
        now g = [there | (_, there, Now) <- g]

    heard m left = case (mover m, word m) of
      (ActorOf i, Just s) | s' : more <- left Map.! i, s == s' -> Just (Map.insert i more left)
      (_, Nothing) -> Just left
      _ -> Nothing

    -- Can everybody that this concerns still say the rest of what it said?
    fits m left = case (mover m, deed m) of
      (HelperOf t, _) -> ever (helpful t)
      (AideOf _, _) -> Now
      (ActorOf _, Parts) -> ever (all agrees (Map.keys (cast w)))
      (ActorOf i, Posts k letter) -> if agrees i && orderly i k then arrives i k letter else Never
      -- a request that nobody takes is one that was never sent, but for the room it takes
      (ActorOf i, Offers k letter)
        | agrees i && orderly i k && (any (tells letter) (left Map.! k) || fated k [killed, "stuck", failed letter] || k `Set.notMember` roomy rules) -> arrives i k letter
        | otherwise -> Never
      (ActorOf i, _) -> ever (agrees i)
      where
        w = leads m
        ever yes = if yes then Now else Never
        failed letter = case letter of { R _ _ (n, _) -> dead ("asked " ++ show n); _ -> "" }
        agrees i = case todo a of
          _ | Gone why <- life a -> null (left Map.! i) && fated i [dead why]
          Says s : _ -> maybe (fated i [killed]) (== s) said
          Aided n : _ -> maybe (fated i [killed]) (`elem` ["Ok " ++ show n, "Err dead actor"]) said
          Holds way from t : _ -> maybe (fated i [killed, "stuck", dead ("asked " ++ show (fst t))]) (tells (R way from t)) said
          Fills k rest taken : _ -> maybe True (`elem` ["sent " ++ show n | n <- [taken .. taken + length rest]]) said
            && (drops i k w || let (waits, heard') = fromTo i k in and [n >= n' | n : _ <- [drop (length waits) heard'], n' : _ <- [rest]])
          Do (Take _) : _ -> said /= Just "-" || null (waitingFor i w)
          Do (TakeFrom k _) : _ -> not (maybe False (\s -> s `elem` ["empty", "deadline"] || "dead actor" `isPrefixOf` s) said) || isNothing (Map.lookup (i, Cast k) (mail w))
          _ -> True
          where
            a = cast w Map.! i
            said = listToMaybe (left Map.! i)
        -- What waits in a mailbox is heard in the order in which it was sent, and before
        -- the mailbox is found empty; only the wait for a sender's end drops anything.
        orderly i k = drops i k w || and (uncurry (zipWith (==)) (fromTo i k)) -- 0, which is unread, is before nothing
        arrives i k letter = if drops i k w || "-" `notElem` takeWhile (not . tells letter) (left Map.! k) then Now else Later
        -- the numbers of actor i that wait at actor k, and the ones that k has yet to say
        fromTo i k = ([n | N n <- Map.findWithDefault [] (k, Cast i) (mail w), n == 0 || own n], [n | s <- left Map.! k, Just n <- [readMaybe s], own n])
          where own n = Map.lookup n (origin rules) == Just i
        -- a helper has said what its caller says
        helpful t = case asker (calls w Map.! t) of
          Helper k (Told s) | asking t k w, s' : _ <- left Map.! k -> case todo (cast w Map.! k) of
            Hears _ : _ -> s == s'
            _ | "Ok [" `isPrefixOf` s' -> "Ok " `isPrefixOf` s
            _ -> s' /= late || s `elem` [late, unheard]
          _ -> True

    -- the world after a move. A letter that its receiver never tells of is `N 0`: it can
    -- only take room, or be taken by an actor that is stopped before it says so.
    unread m left = case deed m of
      Posts k letter | plain k letter -> forget k letter
      Offers k letter | plain k letter -> forget k letter
      _ -> leads m
      where
        plain k letter = not (any (tells letter) (left Map.! k)) && case letter of
          N _ -> True
          R _ _ (n, _) -> not (fated k [killed, "stuck", dead ("asked " ++ show n)])
          Over -> False
        forget k letter = let w = leads m in w { mail = Map.mapWithKey (\(to, _) q -> if to == k then [if l == letter then N 0 else l | l <- q] else q) (mail w) }

    settled w left m = case (mover m, deed m) of
      (HelperOf t, Apart) | Helper k Watches <- asker (calls w Map.! t) -> asking t k w && sure k
      (ActorOf me, Apart) -> must me || blind me
      (_, Apart) -> True
      -- the word that is said next tells which letter it takes, if no other is like it
      (ActorOf me, Takes letter) -> must me && not (fated me ["stuck"]) && me `Set.member` roomy rules && sole me letter
      (ActorOf me, Posts k letter) -> k `Set.member` roomy rules && not (any ("Err dead" `isPrefixOf`) (take 1 (left Map.! me))) && (k == me || must me && patient me k letter)
      (ActorOf me, Answers t) -> must me && airy t
      (AideOf _, Answers t) -> airy t
      (ActorOf me, Entrusts _) -> must me
      (ActorOf me, Ends) -> me `Set.notMember` named rules
      _ -> False
      where
        -- it goes on from here, and has more to say or nobody stopped it: what it does
        -- next is seen
        must i = not (null (left Map.! i)) || not (fated i [killed])
        -- the step is the same whatever the others do
        blind i = case todo (cast w Map.! i) of
          Do step : _ -> case step of { Fill {} -> True; CallAll {} -> True; Rest -> True; Work _ -> True; Tidy -> True; _ -> False }
          _ -> False
        -- a letter that is there sooner changes nothing for one that does not find its
        -- mailbox empty before it has it
        patient me k letter = not (drops me k w) && not (any (`elem` ["-", "empty", "deadline"]) (before k letter))
        before k letter
          | sole k letter && any (tells letter) words' = reverse (dropWhile (not . tells letter) (reverse words'))
          | otherwise = words'
          where words' = left Map.! k
        -- does what its receiver says tell it from every other letter?
        sole k letter = case letter of
          N n -> n `Set.notMember` alike rules
          R _ _ (n, _) -> n `Set.notMember` alike rules
          Over -> Map.findWithDefault 0 k (finishes rules) <= 1
        airy t = case asker (calls w Map.! t) of { Itself k -> k `Set.member` roomy rules; _ -> True }
        -- the caller's word says what each of its helpers is told
        sure k = case (todo (cast w Map.! k), left Map.! k) of
          (_, []) -> False
          (Hears _ : _, _) -> True
          (_, s : _) -> s == late || "Ok [" `isPrefixOf` s

    -- Would somebody notice now how far this has come? Its caller asks a helper, and one
    -- that answers it hears when it has ended. Its caller may be stopped before it says
    -- its word: that comes to something else, so it goes on at any time.
    matters w left who = case who of
      HelperOf t | Helper k _ <- asker (calls w Map.! t) -> k `Set.member` stoppable rules || gathers t k w || any (meets t) (Map.toList (cast w))
      _ -> True
      where
        meets t (i, a) = all ("Err dead actor" `isSuffixOf`) (take 1 (left Map.! i)) && case todo a of
          Holds [] _ t' : _ -> t == t'
          Do Answer : _ -> take 1 (map snd (keeps a)) == [t]
          _ -> False
    gathers t k w = case todo (cast w Map.! k) of { Hears t' : _ -> t == t'; Gathers n _ : _ -> n == fst t; _ -> False }
    asking t k w = gathers t k w || case todo (cast w Map.! k) of { Asks _ _ _ n : _ -> n == fst t; _ -> False }
    -- it waits for that one's end some time, and then drops what that one has sent
    drops i k w = not (null [() | Do (End j _) <- todo (cast w Map.! k), i == j])
    over w nobody = and [case life a of { Gone _ -> True; _ -> nobody && fated i ["stuck"] } | (i, a) <- Map.toList (cast w)]

-- whether a move leaves everybody able to say the rest: it does, it may do so later when
-- it does not now, or it never will
data Fit = Never | Later | Now deriving Eq

-- Is this what an actor says when it has that letter in hand?
tells :: Letter -> String -> Bool
tells letter s = case letter of
  N n -> s == show n
  Over -> s == "done"
  R _ _ (n, _) -> case words (filter (/= ':') s) of
    verb : m : _ -> m == show n && verb `elem` ["asked", "kept", "passed", "dropped", "aside"]
    _ -> False

-- Every outcome that the contract allows, or Nothing past the limit.
outcomes :: Host -> Int -> Scenario -> Maybe (Set.Set [[String]])
outcomes h limit scenario = go Set.empty Set.empty [(world, map (const []) (Map.toList (cast world)))]
  where
    (rules, world) = begin h scenario
    go _ found [] = Just found
    go visited found (s@(w, seen) : more)
      | s `Set.member` visited = go visited found more
      | Set.size visited >= limit = Nothing
      | null after = go visited (Set.insert (zipWith finish seen (Map.elems (cast w))) found) more
      | otherwise = go (Set.insert s visited) found (foldl' (flip (:)) more [(leads m, heard m) | m <- after])
      where
        after = concat (next rules w)
        heard m = case (mover m, word m) of
          (ActorOf i, Just s') -> take i seen ++ [s' : seen !! i] ++ drop (i + 1) seen
          _ -> seen
    finish said a = reverse (case life a of { Gone why -> dead why; _ -> "stuck" } : said)
