-- Precondition discharge: offset reasoning, length atoms and references to
-- earlier parameters (docs/2026-11-30-PRECONDITION-OFFSETS-AND-LEN.md).
-- Each case parses a small program and checks the status of one obligation:
-- what must be proved statically, what must stay a run-time check because
-- proving it would be unsound, and what must be refused.
import Frontend.Parser (program)
import Frontend.Syntax (STop)
import Precond
import Text.Megaparsec (parse, errorBundlePretty)
import Control.Monad (unless)
import Data.List (isInfixOf)

check :: String -> Bool -> IO ()
check label ok = unless ok (error label)

tops :: String -> [STop]
tops src = either (error . errorBundlePretty) id (parse program "precond.fpr" src)

notes :: String -> [PreNote]
notes src = let ts = tops src in fst (applyPreconds (preTable ts) (preInts ts) ts)

statusOf :: String -> String -> String -> [PreStatus]
statusOf src caller callee = [pnStatus n | n <- notes src, pnCaller n == caller, pnCallee n == callee]

errors :: String -> [String]
errors src = let ts = tops src in validatePre (preTable ts)

at :: String
at = unlines
  [ "at : unsafe (xs : List Int) -> (i : Int | i >= 0 and i < len xs) -> Int."
  , "at xs i = case xs of"
  , "  x :: rest -> (case i == 0 of True -> x | False -> at rest (i - 1))"
  , "  | Nil -> 0."
  ]

expect :: String -> [PreStatus] -> [PreStatus] -> IO ()
expect label want got = check (label ++ ": got " ++ show (map render got)) (map render got == map render want)
  where render s = case s of Discharged -> "discharged"; RuntimeCheck -> "check"; BuiltinTrap -> "trap"; Refuted -> "refused"

main :: IO ()
main = do
  -- offsets: i >= 0 proves i + 1 >= 0 for an Int parameter
  let loop = unlines
        [ "sumFrom : unsafe (i : Int | i >= 0) -> Int -> Int -> Int."
        , "sumFrom i n acc = case i < n of True -> sumFrom (i + 1) n (acc + i) | False -> acc."
        ]
  expect "an Int offset is proved" [Discharged] (statusOf loop "sumFrom" "sumFrom")

  -- a length atom over an earlier parameter, with the list pattern facts
  -- and integer tightening (i >= 0, i != 0 gives i >= 1)
  expect "recursion down a list is proved" [Discharged] (statusOf at "at" "at")

  -- guards spelled with listLen, and a length bind
  expect "a listLen guard proves the length precondition" [Discharged]
    (statusOf (at ++ "safeAt xs i | i >= 0, i < listLen xs = at xs i.\nsafeAt _ _ = 0.\n") "safeAt" "at")
  expect "a length bind proves the length precondition" [Discharged]
    (statusOf (at ++ "lastOf xs =\n  n = listLen xs;\n  case n > 0 of True -> at xs (n - 1) | False -> 0.\n") "lastOf" "at")
  expect "a fallback arm after Nil knows the list is non-empty" [Discharged]
    (statusOf (at ++ "headOf xs = case xs of Nil -> 0 | _ -> at xs 0.\n") "headOf" "at")

  -- unsound shortcuts stay run-time checks
  expect "a fact about another list proves nothing" [RuntimeCheck]
    (statusOf (at ++ "other xs ys i | i >= 0, i < listLen ys = at xs i.\nother _ _ _ = 0.\n") "other" "at")
  expect "a local listLen is not the length" [RuntimeCheck]
    (statusOf (at ++ "shadowed xs i =\n  listLen = fn l -> 100;\n  case i >= 0 of True -> (case i < listLen xs of True -> at xs i | False -> 0) | False -> 0.\n") "shadowed" "at")
  expect "a pattern that rebinds the list drops its length fact" [RuntimeCheck]
    (statusOf (unlines
      [ at
      , "rebound : unsafe (xs : List Int) -> (i : Int | i >= 0 and i < len xs) -> Int."
      , "rebound xs i = case xs of y :: xs -> at xs i | Nil -> 0."
      ]) "rebound" "at")
  let wide = unlines
        [ "wide : (k : I32 | k >= 0) -> I32."
        , "wide k = k."
        , "wrapper : (k : I32 | k >= 0) -> I32."
        , "wrapper k = wide (k + 1)."
        ]
  expect "fixed-width arithmetic may wrap, so no offset reasoning" [RuntimeCheck] (statusOf wide "wrapper" "wide")

  -- a provably false length obligation is refused
  expect "an index at the length is refused" [Refuted]
    (statusOf (at ++ "past xs = at xs (listLen xs).\n") "past" "at")

  -- validation
  let refusedWith label src needle =
        check (label ++ ": " ++ show (errors src)) (any (needle `isInfixOf`) (errors src))
  refusedWith "a later parameter is not in scope"
    "f : (i : Int | i < len xs) -> (xs : List Int) -> Int.\nf a b = 0.\n" "free predicate names"
  refusedWith "a Vector length is not an atom yet"
    "f : (v : Vector Int) -> (i : Int | i < len v) -> Int.\nf a b = 0.\n" "len needs a List or String"
  check "a String length is an atom"
    (null (errors "f : (s : String) -> (i : Int | i >= 0 and i < len s) -> Int.\nf a b = 0.\n"))
  -- Only a predicate that names an earlier parameter is rewritten; a
  -- measure keeps its names (Safety reads them), so existing contract
  -- hashes do not move.
  check "a predicate naming no earlier parameter is unchanged"
    (not ("$arg" `isInfixOf` show (tops "g : (s : Add) -> (n : Int | n > 0) -> Int.\n")))
  check "a measure naming an earlier parameter is unchanged"
    (not ("$arg" `isInfixOf` show (tops "g : (sum : Int) -> (i : Int | i >= 0 and measure (sum - i)) -> Int.\n")))
  check "a value predicate naming an earlier parameter is rewritten"
    ("$arg0.xs" `isInfixOf` show (tops "g : (xs : List Int) -> (i : Int | i < len xs) -> Int.\n"))
  putStrLn "preconditions: all cases pass"
