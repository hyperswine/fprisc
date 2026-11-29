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

-- as the compiler: refined aliases expand before the table is built
expanded :: String -> [STop]
expanded src = let ts = tops src in expandRefined (refinedTable ts) ts

notes :: String -> [PreNote]
notes src = let ts = expanded src in fst (applyPreconds (preTable ts) (preInts ts) ts)

statusOf :: String -> String -> String -> [PreStatus]
statusOf src caller callee = [pnStatus n | n <- notes src, pnCaller n == caller, pnCallee n == callee]

errors :: String -> [String]
errors src = let ts0 = tops src; ts = expanded src
             in refinedErrors (refinedTable ts0) ts0 ++ validatePre (preTable ts) ++ validatePreUses (preTable ts) ts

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

  -- fixed widths: literals are width constants, guards prove, wrapping does not
  let wide2 = unlines
        [ "wide : (k : I32 | k >= 0 and k < 100) -> I32."
        , "wide k = k."
        , "guarded : I32 -> I32."
        , "guarded k = case k >= I32.trunc 0 of True -> (case k < I32.trunc 100 of True -> wide k | False -> k) | False -> k."
        , "wrapped : (k : I32 | k >= 0) -> I32."
        , "wrapped k = case k == I32.trunc 2147483647 of True -> wide (k + I32.trunc 1) | False -> k."
        , "tooBig k = wide (I32.trunc 200)."
        ]
  expect "an I32 guard proves an I32 precondition" [Discharged] (statusOf wide2 "guarded" "wide")
  expect "I32 arithmetic past the range proves nothing" [RuntimeCheck] (statusOf wide2 "wrapped" "wide")
  expect "an I32 constant outside the predicate is refused" [Refuted] (statusOf wide2 "tooBig" "wide")
  check "an I32 predicate's literals are I32 constants"
    ("I32.trunc" `isInfixOf` show (preTable (tops wide2)))

  -- require: proved, refused, checked, and a fact afterwards
  let req = unlines
        [ "scale : (n : Int | n > 0) -> Int -> Int."
        , "scale n x = n * x."
        , "total n x =\n  _ = require (n > 0) \"positive\";\n  scale (n + 1) x."
        , "proved n | n > 5 =\n  _ = require (n > 3);\n  n."
        , "proved _ = 0."
        , "refused n | n > 5 =\n  _ = require (n < 3);\n  n."
        , "refused _ = 0."
        ]
  expect "an unproved require is one check" [RuntimeCheck] (statusOf req "total" "require")
  expect "a require is a fact for the rest of the block" [Discharged] (statusOf req "total" "scale")
  expect "a require the guard proves is free" [Discharged] (statusOf req "proved" "require")
  expect "a false require is refused" [Refuted] (statusOf req "refused" "require")
  expect "a local require is not the builtin" []
    (statusOf "f n =\n  require = fn c -> c;\n  _ = require (n > 0);\n  n.\n" "f" "require")

  -- refined aliases
  let alias = unlines
        [ "Pos = Type (n : Int | n > 0)."
        , "double : Pos -> Int."
        , "double n = n * 2."
        , "bounded : (n : Pos | n < 100) -> Int."
        , "bounded n = double n."
        , "caller n | n > 0, n < 100 = bounded n."
        , "caller _ = 0."
        ]
  expect "an alias predicate is a parameter contract" [Discharged] (statusOf alias "bounded" "double")
  expect "an alias predicate conjoins with the parameter's own" [Discharged] (statusOf alias "caller" "bounded")
  check "an alias expands to its base type" (not ("TCon \"Pos\"" `isInfixOf` show (expanded alias)))

  -- a provably false length obligation is refused
  expect "an index at the length is refused" [Refuted]
    (statusOf (at ++ "past xs = at xs (listLen xs).\n") "past" "at")

  -- validation
  let refusedWith label src needle =
        check (label ++ ": " ++ show (errors src)) (any (needle `isInfixOf`) (errors src))
  refusedWith "a later parameter is not in scope"
    "f : (i : Int | i < len xs) -> (xs : List Int) -> Int.\nf a b = 0.\n" "free predicate names"
  refusedWith "a literal must fit the parameter's width"
    "f : (k : I32 | k < 3000000000) -> I32.\nf k = k.\n" "does not fit I32"
  refusedWith "a length cannot be compared with a fixed-width value"
    "f : (xs : List Int) -> (k : I32 | k < len xs) -> I32.\nf xs k = k.\n" "len is an Int"
  refusedWith "a refined alias as a result is refused"
    "Pos = Type (n : Int | n > 0).\nf : Int -> Pos.\nf x = x.\n" "as the result of f"
  refusedWith "a refined alias inside a type is refused"
    "Pos = Type (n : Int | n > 0).\nf : List Pos -> Int.\nf x = 1.\n" "inside a parameter type of f"
  refusedWith "a top-level require is refused"
    "require x = x.\n" "precondition builtin"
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
