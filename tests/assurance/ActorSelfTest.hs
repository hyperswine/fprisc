-- Intent: show that the actor check would notice a fault. What the model allows is held
-- against sets worked out by hand; the quick judge is held against every outcome of
-- scenarios that are small enough to have them all counted, and has to refuse each of
-- those with one thing changed in it. Runtimes with a fault put into them have to be
-- caught by the corpus (`planted`; a night's work, for each has to be built).
module ActorSelfTest (Permitted, selfTest, Planted (..), planted, plant) where

import Control.Exception (evaluate)
import Control.Monad
import Data.List (isPrefixOf, nub, tails)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import System.Directory
import System.FilePath
import ActorModel
import ActorScenarios
import Process (pool)

-- small scenarios, and all that may come of each on one hart
type Permitted = Map.Map Int (Scenario, Set.Set [[String]])

-- on so many threads, with the small scenarios of these numbers
selfTest :: Int -> [Int] -> IO Permitted
selfTest wide numbers = do
  forM_ byHand $ \(what, h, s, want) -> do
    let got = outcomes h 20000 s
    ensure (what ++ ": the model allows\n" ++ maybe "too much to count" (unlines . map show . Set.toList) got ++ "and not\n" ++ unlines (map show want)) (got == Just (Set.fromList want))
    compared h s (Set.fromList want)
  -- The bounded ring rounds 15 up to 16. After the next tell fails, the
  -- recipient can exit before a timed group request gets admitted.
  let race = Scenario [Part 15 [], Part 0 [Fill 0 32 1, Tell 0 33, CallAll 5 [0] [] 34]]
      observed n = [["dead actor"], ["sent " ++ show n, "Err mailbox full", "Err dead actor", "dead actor"]]
      one = Host False True
  case outcomes one 100000 race of
    Just allowed -> forM_ [(16 :: Int, Allowed), (17, Forbidden)] $ \(n, verdict) -> do
      ensure "exhaustive mailbox admission race" (Set.member (observed n) allowed == (verdict == Allowed))
      check one race (observed n) verdict
    Nothing -> fail "exhaustive mailbox admission race exceeded its search budget"
  sets <- pool wide [ do
      let s = tiny n
      case outcomes h 10000 s of
        Nothing -> pure Nothing
        Just set -> Just (n, s, set) <$ compared h s set
    | h <- [Host False True, Host True True, Host False False], n <- numbers ]
  pure (Map.fromList [(n, (s, set)) | Just (n, s, set) <- take (length numbers) sets])
  where
    compared h s set = do
      forM_ (spread 200 (Set.toList set)) $ \o -> check h s o Allowed
      forM_ [c | o <- spread 6 (Set.toList set), c <- changed o, c `Set.notMember` set] $ \o -> check h s o Forbidden
    check h s o want = do
      got <- evaluate (judge h 100000 s o)
      ensure ("the judge says " ++ show got ++ " of\n" ++ show s ++ "\n" ++ show o ++ "\nand all outcomes counted say " ++ show want) (got == want)
    spread n xs = [x | (i, x) <- zip [0 :: Int ..] xs, i `mod` max 1 (length xs `div` n) == 0]

ensure :: String -> Bool -> IO ()
ensure what ok = unless ok (fail ("the actor check's self-test: " ++ what))

-- an outcome with one saying left out, exchanged with the next one or put in the place of
-- another, or with another end
changed :: [[String]] -> [[[String]]]
changed o = nub (concat [map (put i) (without ws ++ exchanged ws ++ [take k ws ++ [w'] ++ drop (k + 1) ws | k <- [0 .. length ws - 2], w' <- others, w' /= ws !! k]
    ++ [init ws ++ [e] | e <- ["dead actor", "dead actor: killed", "stuck"], e /= last ws]) | (i, ws) <- zip [0 ..] o])
  where
    put i ws = take i o ++ [ws] ++ drop (i + 1) o
    without ws = [take k ws ++ drop (k + 1) ws | k <- [0 .. length ws - 2]]
    exchanged ws = [take k ws ++ [b, a] ++ drop (k + 2) ws | (k, a : b : _ : _) <- zip [0 ..] (tails ws)]
    others = ["Ok ()", "Err dead actor", "-", "deadline", "Err deadline exceeded (outcome unknown)", "dead actor", "1", "done"]

-- What the contract allows in small cases, from reading it (semantics §10).
byHand :: [(String, Host, Scenario, [[[String]]])]
byHand =
  [ ("one sender's messages keep their order", native, crew [[Tell 1 1, Tell 1 2], [Take Forever, Take Forever]], [[["Ok ()", "Ok ()", end], ["1", "2", end]]])
  , ("two senders' messages have none", native, crew [[Tell 2 1], [Tell 2 2], [Take Forever, Take Forever]], [[["Ok ()", end], ["Ok ()", end], [a, b, end]] | (a, b) <- [("1", "2"), ("2", "1")]])
  , ("a call", native, crew [[Call Plain 1 [] 1], [Take Forever]], [[["Ok 11", end], ["asked 1: Ok ()", end]]])
  , ("a call to one that ends", native, crew [[Call Plain 1 [] 1], []], [[["Err dead actor", end], [end]]])
  , ("a request that is dropped", native, crew [[Call Plain 1 [Drop] 1], [Take Forever]], [[["Err dead actor", end], ["dropped 1", end]]])
  , ("a request that is passed on", native, crew [[Call Plain 1 [Pass 2] 1], [Take Forever], [Take Forever]], [[["Ok 12", end], ["passed 1", end], ["asked 1: Ok ()", end]]])
  , ("zero-time fanout admits nothing", native, crew [[CallAll 0 [1] [] 1], [Take Forever]],
      [[["Err deadline exceeded before admission", end], ["stuck"]]])
  , ("a late answer is nobody's", native, crew [[Call (Until 2) 1 [] 1, Call Plain 1 [] 2], [Take Forever, Take Forever]],
      [ [["Ok 11", "Ok 21", end], ["asked 1: Ok ()", "asked 2: Ok ()", end]]
      , [["Err deadline exceeded (outcome unknown)", "Ok 21", end], ["asked 1: Ok ()", "asked 2: Ok ()", end]]
      , [["Err deadline exceeded before admission", "Ok 21", end], ["asked 2: Ok ()", "stuck"]] ])
  , ("a message told on the way is read as one", native, crew [[Call Plain 1 [First 2] 1, Take Forever], [Take Forever]], [[["Ok 11", "2", end], ["asked 1: Ok ()", end]]])
  , ("a mailbox has room for eight", native, Scenario [Part 1 [Fill 0 9 1, Take Forever]], [[["sent 8", "1", end]]])
  , ("Sol's is never full", sol, Scenario [Part 1 [Fill 0 9 1, Take Forever]], [[["sent 9", "1", end]]])
  , ("messages come before the end of their sender", native, crew [[Tell 1 1, Fail 2], [TakeFrom 0 Forever, TakeFrom 0 Forever]], [[["Ok ()", end ++ ": failed 2"], ["1", end ++ ": failed 2", end]]])
  , ("an actor that is stopped", native, crew [[Stop 1, TakeFrom 1 Forever], [Tell 0 1, Tell 0 2]],
      [[[killed, end], [killed]], [["1", end], [killed]], [["1", end], ["Ok ()", killed]], [["1", end], ["Ok ()", "Ok ()", killed]], [["1", end], ["Ok ()", "Ok ()", end]]])
  , ("an actor that stops itself", native, crew [[Stop 0, Tell 1 1], [TakeFrom 0 Forever]], [[[killed], [killed, end]]])
  -- "Err dead actor": the other one has ended, so it had stopped this one before.
  , ("a failure after a stop is no longer its end", racing, crew [[Stop 1], [Tell 0 1, Fail 3]],
      [[[end], said] | said <- [["Ok ()", end ++ ": failed 3"], ["Ok ()", killed], ["Err dead actor", killed], [killed]]])
  -- It goes on until its core lets go of it. The one that it started for `T.aside` can no
  -- longer tell it anything, or told it the first of two things.
  , ("nothing reaches a stopped actor", racing, crew [[Stop 1], [Side 1 2, Take Glance]],
      [[[end], said] | said <- [["Ok 2", "1", end], ["Ok 2", "1", killed], ["Ok 2", killed], [killed], ["Err dead actor", killed], ["Err dead actor", "-", killed], ["Err dead actor", "1", killed]]])
  ]
  where
    native = Host False True
    racing = Host True True
    sol = Host False False
    crew = Scenario . map (Part 0)
    end = "dead actor"
    killed = "dead actor: killed"

-- ---- faults put into a runtime ------------------------------------------------------

-- `was` stands exactly once in that file; the player that has to notice
data Planted = Planted { defect :: String, file :: FilePath, was, becomes :: String, by :: String }

-- Those that this check or the work on it has found, and some more of their kinds.
planted :: [Planted]
planted =
  [ Planted "a request is passed on only when its caller still lives" "std/typedactor.fpr"
      "  _ = A.sendSureResult self b (request (Handle.toReply (from, id, toInt b)));\n  _ = A.untilRoom self (fn _ -> Handle.moved (Handle.toActor from) id b);\n  Unit.\n"
      "  case A.untilRoom self (fn _ -> Handle.moved (Handle.toActor from) id b) of\n      Err why -> Unit\n    | Ok u -> _ = A.sendSureResult self b (request (Handle.toReply (from, id, toInt b))); Unit.\n" "one"
  , Planted "an actor that stops itself gives no reason" "runtime/actors_api.inc" "  stopped_for(a, \"killed\");" "  if (a != fpr_hart()->current) stopped_for(a, \"killed\");" "one"
  , Planted "an actor's own stop returns when another core has just stopped it" "runtime/actors_api.inc" "  if (a == fpr_hart()->current) {\n    /* its own stop" "  if (st == ST_DEAD) return V_UNIT;\n  if (a == fpr_hart()->current) {\n    /* its own stop" "shaken"
  , Planted "a stop after the end is given as its reason" "runtime/actors_chan.inc" "&a->ending, &open, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;" "&a->ending, &open, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {}" "one"
  , Planted "a failure after a stop is given as its reason" "runtime/actors_chan.inc" "  while (__atomic_load_n(&a->ending, __ATOMIC_ACQUIRE) == 1) {}\n" "  while (__atomic_load_n(&a->ending, __ATOMIC_ACQUIRE) == 1) {}\n  if (failure) why_set(a, failure);\n" "shaken"
  , Planted "an actor that is stopped counts as gone while it still runs" "runtime/actors_chan.inc" "return __atomic_load_n(&s->gone, __ATOMIC_SEQ_CST) != 0;" "return __atomic_load_n(&s->var, __ATOMIC_SEQ_CST) == ST_DEAD;" "shaken"
  , Planted "an answer is not held against the request" "runtime/actors_api.inc" "if (answer && (ours || id == TAG(0))) return ok_of(m);" "if (answer) return ok_of(m);" "one"
  , Planted "a sender gets a ring of its own while the shared one has its messages" "runtime/actors_chan.inc" "if (!free_slot || sh_holds(a, &ch[SHIDX], key, how == CH_CLAIM_LOCKED)) return" "if (!free_slot) return" "one"
  , Planted "a mailbox takes one message more than it holds" "runtime/actors_api.inc" "    if (rt - c->rh_seen < rv->cap) {\n" "    if (rt - c->rh_seen <= rv->cap) {\n" "one"
  , Planted "a receive from one sender takes from any" "runtime/actors_api.inc" "static int take_from(acb_t *a, uw sender, V *m) {\n" "static int take_from(acb_t *a, uw sender, V *m) {\n  if (take_any(a, m)) return 1;\n" "one"
  , Planted "a deadline is told five milliseconds early" "runtime/actors_api.inc" "UINT64_MAX : ms * 10000;" "UINT64_MAX : (ms > 5 ? ms - 5 : 0) * 10000;" "one"
  , Planted "an actor blocks without a last look" "runtime/actors_chan.inc" "  if (pred(a, arg)) { /* a message slid in while we were deciding */\n" "  if (0) {\n" "shaken" ]

-- a tree with that fault in it, for a compiler to take its library and runtime from
plant :: FilePath -> FilePath -> Planted -> IO ()
plant root tree p = do
  forM_ ["std", "core", "runtime", "machine", "Makefile", "sol"] $ \name -> do
    folder <- doesDirectoryExist (root </> name)
    if folder then copied (root </> name) (tree </> name) else createDirectoryIfMissing True tree >> copyFile (root </> name) (tree </> name)
  text <- readFile (tree </> file p)
  let (before, rest) = breakOn (was p) text
  ensure ("\"" ++ defect p ++ "\" cannot be put into " ++ file p ++ " any more: write it anew") (was p `isPrefixOf` rest && length [() | t <- tails text, was p `isPrefixOf` t] == 1)
  removeFile (tree </> file p)
  writeFile (tree </> file p) (before ++ becomes p ++ drop (length (was p)) rest)
  where
    copied from to = do
      createDirectoryIfMissing True to
      names <- listDirectory from
      forM_ names $ \n -> doesDirectoryExist (from </> n) >>= \d -> if d then copied (from </> n) (to </> n) else copyFile (from </> n) (to </> n)
    breakOn what text = case [n | (n, t) <- zip [0 ..] (tails text), what `isPrefixOf` t] of
      n : _ -> splitAt n text
      [] -> (text, "")
