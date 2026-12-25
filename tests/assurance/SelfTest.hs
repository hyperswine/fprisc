-- Intent: show, on every run and with a sound compiler, that the suite would
-- notice a bad one. The answers are held against ones worked out by hand, every
-- form is shown to matter to some line of the push corpus, and defects put into
-- a pretended target have to come out as small tests of the right kind.
module SelfTest (selfTest) where

import Control.Monad
import qualified Data.ByteString.Char8 as B
import Data.Char (isAlpha, isDigit)
import Data.IORef
import Data.List (isInfixOf, isPrefixOf, nub, partition)
import qualified Data.Map.Strict as Map
import GHC.Clock (getMonotonicTime)
import System.Directory
import System.FilePath
import Batch
import Faults
import Forms
import Process
import Runner
import Targets
import Terms

selfTest :: FilePath -> IO ()
selfTest dir = do
  createDirectoryIfMissing True dir
  forM_ byHand $ \(what, got, want) -> ensure (what ++ ": " ++ show got) (got == want)
  forM_ (rows ++ map right faults) $ \r -> ensure ("the text of " ++ name r ++ " does not work its parts out once each, in their order") (inTurn r)
  forM_ [(t, v) | t <- types, v <- simplest t ++ [some w | TOpt u <- [t], w <- simplest u] ++ [L [w] | TList u <- [t], w <- simplest u]] $ \(t, v) ->
    ensure ("a changed " ++ show v ++ " is no " ++ show t) (t `holds` skewed t v && (skewed t v /= v || empty v))
  forM_ forms $ \r -> ensure ("no push case shows what " ++ name r ++ " means") (any (tells r . body) (Map.findWithDefault [] (name r) using))
  forM_ (map faultFor [faultFrom .. faultFrom + 2 * length faults - 1]) $ \w -> do
    let n = ident (sound w)
        differ = [() | (p, q) <- zip (texts (sound w)) (texts (broken w)), p /= q]
    ensure ("mistake " ++ show n ++ " is not one line's") (length (texts (sound w)) == length (texts (broken w)) && length differ == 1)
    ensure ("mistake " ++ show n ++ " does not count where it stands") (stillWrong w)
  endings
  mapM_ pretend [ minBound .. maxBound ]
  blaming
  where
    texts = map snd . source . pure
    -- the answers rest on it: which of two parts stops a case is which comes first
    inTurn r = [n | n <- places (text r), n `elem` parts] == parts
      where parts = [n | (n, A _) <- zip [0 ..] (ins r)]
    places t = case dropWhile (/= '$') t of
      '$' : after -> let (digits, more) = span isDigit after in [read digits :: Int | not (null digits), not (any isAlpha (take 1 more))] ++ places more
      _ -> []
    -- a form's changed meaning has to give the form around it something it can take
    types = plainTypes ++ [f t | f <- [TList, TOpt, TMap, TSorted, TVec, TPair TText, flip TPair TInt], t <- plainTypes ++ [TList TInt, TOpt TInt, TPair TInt TText]]
    plainTypes = [TInt, TBool, TText, TRow, TShape, TI32, TI64, TF64]
    empty v = case v of { L ws -> all empty (take 1 ws); M kvs -> all (empty . snd) (take 1 kvs); P a _ -> empty a; _ -> False }
    holds t v = case (t, v) of
      (TInt, N _) -> True
      (TBool, B _) -> True
      (TText, T _) -> True
      (TRow, R _ _) -> True
      (TShape, C c _) -> c `notElem` ["Some", "None"]
      (TF64, D _) -> True
      (TList u, L vs) -> all (holds u) vs
      (TVec u, L vs) -> all (holds u) vs
      (TOpt _, C "None" []) -> True
      (TOpt u, C "Some" [w]) -> holds u w
      (TPair a b, P p q) -> holds a p && holds b q
      (TMap u, M kvs) -> all (holds u . snd) kvs
      (TSorted u, M kvs) -> all (holds u . snd) kvs
      (_, W _) -> t `elem` [TI32, TI64]
      _ -> False
    forms = shared ++ native1
    corpus = [fst (caseFor n) | n <- [0 .. length shared - 1] ++ map (nativeFrom +) [0 .. length native1 - 1]]
    using = Map.fromListWith (flip (++)) [(f, [c]) | c <- corpus, f <- features (body c)]
    ensure what ok = unless ok (fail ("assurance self-test: " ++ what))

    -- ---- the process layer: a hang, a crash and a program that is not there
    endings = do
      let sh n limit text = (\(e, o, _) -> (e, o)) <$> call (Call "/bin/sh" ["-c", text] [] limit (dir </> n))
      late <- sh "late" 0.3 "echo begun; trap '' TERM; sleep 30; echo ended"
      ensure "a hung program is ended" (late == (Late, "begun\n"))
      crash <- sh "crash" 20 "kill -9 $$"
      ensure "a signal is told from an exit" (fst crash == Signalled 9)
      (absent, _, _) <- call (Call (dir </> "nothing") [] [] 20 (dir </> "absent"))
      ensure "a missing program is no answer" (case absent of { Unstarted _ -> True; _ -> False })

    -- ---- defects of a pretended target
    pretend defect = do
      let at = dir </> show defect
          culprit = "list-append"
          (with', without') = partition ((culprit `elem`) . features . body) (filter ((< nativeFrom) . ident) corpus)
          cs = take 5 without' ++ take 1 with' ++ take 3 (drop 5 without')
          guilty = map ident (take 1 with')
      trials <- newIORef 0
      turns <- newIORef (0 :: Int)
      begun <- getMonotonicTime
      let lab = Lab 2 at trials (begun + 60)
          target = Target ("pretended-" ++ show defect) False Nothing (\_ _ -> pure (Printed [])) $ \_ src _ -> do
            text <- lines . B.unpack <$> B.readFile src
            right' <- lines . B.unpack <$> B.readFile (src -<.> "expected")
            turn <- atomicModifyIORef' turns (\k -> (k + 1, k))
            pure (act defect turn (any ("L.append " `isInfixOf`) text) text right')
      verdict <- attempt target (at </> "cases") (Sound cs)
      case (defect, verdict) of
        (_, Nothing) -> fail ("assurance self-test: " ++ show defect ++ " was not noticed")
        (_, Just (why, named)) -> do
          ensure (show defect ++ " told as " ++ show why) (kind defect why)
          ensure (show defect ++ " laid to " ++ show named) (case defect of
            -- its last lines are lost, so the first missing one says little
            Crash -> named == take 3 (nub (map fst (inOrder cs)))
            Hang -> take 1 named == guilty
            _ -> named == guilty)
          report <- investigate lab target why named (Sound cs)
          saved <- doesDirectoryExist (at </> "regressions") >>= \there -> if there then listDirectory (at </> "regressions") else pure []
          if defect == NowAndThen then ensure "an unsteady failure makes no test" (null saved && any ("not every time" `isInfixOf`) report) else do
            ensure (show defect ++ " makes one test, not " ++ show saved) (length saved == 2)
            text <- readLatin (at </> "regressions" </> head' [f | f <- saved, takeExtension f == ".fpr"])
            want <- readLatin (at </> "regressions" </> head' [f | f <- saved, takeExtension f == ".expected"])
            let small = [l | l <- lines text, ("c" ++ show (head' guilty) ++ " x = ") `isPrefixOf` l]
            ensure (show defect ++ " is still in the small test") ("L.append " `isInfixOf` text)
            ensure (show defect ++ " is small: " ++ concat small) (length small == 1 && length (concat small) < 70)
            ensure (show defect ++ " keeps the right answers") (length (lines want) == length inputs && all (not . ("WRONG" `isInfixOf`)) (lines want))
    readLatin f = B.unpack <$> B.readFile f
    head' xs = case xs of { x : _ -> x; [] -> error "assurance self-test: nothing kept" }

    -- ---- blame: the owner of the line, or the case that needs the effect
    blaming = do
      let ws = [w | k <- [0 .. length faults - 1], let w = faultFor (faultFrom + k), stage (fault w) == Types]
          program' = Mistaken ws (map (fst . caseFor) [0, 1])
          src = source (members program')
          at n = head' [k | (k, (Just m, l)) <- zip [1 :: Int ..] src, m == n, ("c" ++ show n ++ " x = ") `isPrefixOf` l]
          say (w, k) = "  * /some/where/case.fpr:" ++ show (at (ident (sound w)) :: Int) ++ ":7: in c" ++ show (ident (sound w)) ++ ": " ++ (if k then reason (fault w) else "something else")
          verdict ms = judge program' (Refused ms)
      ensure "all mistakes told" (verdict [say (w, True) | w <- ws] == Nothing)
      ensure "a mistake left out" (verdict [say (w, True) | w <- drop 1 ws] == Just (Misdirected, [ident (sound (head' ws))]))
      ensure "a mistake told with another reason" (verdict (say (head' ws, False) : [say (w, True) | w <- drop 1 ws]) == Just (Misdirected, [ident (sound (head' ws))]))
      ensure "a sound case blamed" (verdict (("  * /x/case.fpr:" ++ show (at 1) ++ ": in c1: no") : [say (w, True) | w <- ws]) == Just (Misdirected, [1]))
      ensure "a mistake accepted" (judge program' (Printed []) == Just (Accepted, []))

data Defect = WrongDigit | LostLine | Refusal | Crash | Hang | NowAndThen deriving (Eq, Show, Enum, Bounded)

kind :: Defect -> Failure -> Bool
kind defect why = case (defect, why) of
  (WrongDigit, Different) -> True
  (LostLine, Different) -> True
  (NowAndThen, Different) -> True
  (Refusal, Rejected _) -> True
  (Crash, Stopped "run" (Signalled 11)) -> True
  (Hang, Stopped "run" Late) -> True
  _ -> False

-- what the pretended target does with a program, given the right answers
act :: Defect -> Int -> Bool -> [String] -> [String] -> Outcome
act defect turn here text right'
  | not here = Printed right'
  | otherwise = case defect of
      WrongDigit -> Printed (map spoil right')
      LostLine -> Printed [l | (k, l) <- zip [0 :: Int ..] right', not (k > 0 && spoil l /= l)]
      Refusal -> Refused ["  * /some/where/case.fpr:" ++ show line' ++ ":9: in " ++ owner ++ ": Type mismatch in application of append. I expected X here" | (line', l) <- zip [1 :: Int ..] text, "L.append " `isInfixOf` l, let owner = takeWhile (/= ' ') l]
      Crash -> Broke "run" (Signalled 11) []
      Hang -> Broke "run" Late (takeWhile (\l -> spoil l == l) right')
      NowAndThen -> Printed (if turn < 2 then map spoil right' else right')
  where
    -- the lines of the case that has the form in its text
    guilty = [drop 1 (takeWhile (/= ' ') l) | l <- text, "L.append " `isInfixOf` l]
    spoil l = if takeWhile (/= ' ') l `elem` guilty then l ++ " WRONG" else l

-- Answers worked out by hand from the written semantics, one for each rule that
-- is easy to get wrong in the same way in two programs.
byHand :: [(String, [String], [String])]
byHand =
  [ ("division rounds down", at (use "divide-checked" [x, lit 2]), ["-2", "0", "0", "2", "2305843009213693951"])
  , ("the remainder has the divisor's sign", at (use "modulo-checked" [x, lit (-2)]), ["-1", "0", "-1", "-1", "-1"])
  , ("dividing by zero is a trap", at (use "divide-checked" [lit 1, x]), ["-1", "trap zero", "1", "0", "0"])
  , ("a condition decides what runs", at (App (form' "if") 0 [(0, TInt)] [E (use "compare <" [x, lit 1]), F [] (lit 7), F [] (App (form' "stop") 0 [(0, TInt)] [I 5])]), ["7", "7", "trap 5", "trap 5", "trap 5"])
  , ("a name can be bound again", at (App (form' "let") 0 [(0, TInt), (1, TInt)] [E (use "add" [x, lit 1]), F [("x", TInt)] (use "multiply" [x, x])]), ["4", "1", "4", "36", "21267647932558653966460912964485513216"])
  , ("text is counted in bytes", at (use "text-length" [Lit TText (T "\xE6\xB0\xB4\&a")]), replicate 5 "4")
  , ("a negative argument is bracketed", at (App (form' "some") 0 [(0, TInt)] [E x]), ["Some (-3)", "Some 0", "Some 1", "Some 5", "Some 4611686018427387903"])
  , ("of two orders the one given last decides", take 1 (at (App (form' "list-sort-two-keys") 0 [(0, TInt)]
      [ F [("a", TInt)] (Var "a" TInt)
      , F [("b", TInt)] (App (form' "if") 1 [(0, TText)] [E (use "compare <" [Var "b" TInt, lit 2]), F [] (Lit TText (T "b")), F [] (Lit TText (T "a"))])
      , E (Lit (TList TInt) (L [N 3, N 1, N 2])) ])), ["[2, 3, 1]"])
  , ("a record shows its fields by name", at (use "record" [x, Lit TText (T "b")]), ["{count = " ++ show n ++ ", name = b}" | n <- inputs])
  ]
  where
    x = Var "x" TInt
    lit = Lit TInt . N
    form' n = case [r | r <- rows, name r == n] of { r : _ -> r; [] -> error ("assurance self-test: no form " ++ n) }
    use n args = App (form' n) 0 [] (map E args)
    at e = [either (\why -> case why of { Trap t -> "trap " ++ t; other -> show other }) shown (outcome n e) | n <- inputs]
