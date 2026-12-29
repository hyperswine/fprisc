-- Precondition discharge: offset reasoning, length atoms and references to
-- earlier parameters (docs/2026-11-30-PRECONDITION-OFFSETS-AND-LEN.md).
-- Each case parses a small program and checks the status of one obligation:
-- what must be proved statically, what must stay a run-time check because
-- proving it would be unsound, and what must be refused.
import Frontend.Parser (program)
import Precond
import Text.Megaparsec (parse, errorBundlePretty)
import Control.Monad (unless)
import Data.List (isInfixOf, isPrefixOf, tails)
import qualified Data.Map.Strict as M
import Frontend.Syntax (STop (..))

check :: String -> Bool -> IO ()
check label ok = unless ok (error label)

tops :: String -> [STop]
tops src = either (error . errorBundlePretty) id (parse program "precond.fpr" src)

-- as the compiler: refined aliases expand before the table is built
expanded :: String -> [STop]
expanded src = let ts = tops src; tab = refinedTable ts in expandRefined tab (refinedCtors tab ts) ts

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
  where render s = case s of Discharged -> "discharged"; RuntimeCheck -> "check"; BuiltinTrap -> "trap"; Refuted -> "refused"; Unproved -> "unproved"; IndexTrap -> "open"

main :: IO ()
main = do
  -- A literal has the same length at a call site as under a local bind.
  let lengths = unlines
        [ "s : (x : String | len x > 0) -> Int."
        , "s x = 1."
        , "l : (x : List Int | len x > 0) -> Int."
        , "l x = 1."
        , "bytes : (x : String | len x == 2) -> Int."
        , "bytes x = 1."
        , "utf u = bytes \"é\"."
        , "emptyS u = s \"\"."
        , "fullS u = s \"hi\"."
        , "emptyL u = l []."
        , "fullL u = l [1]."
        ]
  mapM_ (\(who, callee, verdict) -> expect who [verdict] (statusOf lengths who callee))
    [("utf","bytes",Discharged), ("emptyS","s",Refuted), ("fullS","s",Discharged), ("emptyL","l",Refuted), ("fullL","l",Discharged)]
  let rejected src = not (null (refusals ChecksAtRunTime (notes src)))
  mapM_ (\src -> check ("expected invalid index: " ++ src) (rejected src))
    [ "f u = [1,2] ! 5."
    , "f u = Vector.get 3 (Vector.fromList [1,2,3])."
    , "f u = v = Vector.fromList [1]; Vector.set 1 9 v."
    , "f u = String.at \"é\" 2."
    , "f xs = xs ! -1."
    , "f u = i = 2; [1,2] ! i."
    , "f u = [1,2] |> Vector.fromList |> Vector.get 2."
    ]
  mapM_ (\src -> check ("unexpected refusal: " ++ src) (not (rejected src)))
    [ "f u = String.at \"é\" 1."
    , "f i = [1,2] ! i."
    , "f u = [1,2] ! 1."
    , "f u = xs = [1]; (fn xs -> xs ! 2) [1,2,3]."
    , "f u = Vector.set 0 9 (Vector.fromList [1])."
    ]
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
        , "guarded k = case k >= I32.truncN 0 of True -> (case k < I32.truncN 100 of True -> wide k | False -> k) | False -> k."
        , "wrapped : (k : I32 | k >= 0) -> I32."
        , "wrapped k = case k == I32.truncN 2147483647 of True -> wide (k + I32.truncN 1) | False -> k."
        , "tooBig k = wide (I32.truncN 200)."
        ]
  expect "an I32 guard proves an I32 precondition" [Discharged] (statusOf wide2 "guarded" "wide")
  expect "I32 arithmetic past the range proves nothing" [RuntimeCheck] (statusOf wide2 "wrapped" "wide")
  expect "an I32 constant outside the predicate is refused" [Refuted] (statusOf wide2 "tooBig" "wide")
  check "an I32 predicate's literals are I32 constants"
    ("I32.truncN" `isInfixOf` show (preTable (tops wide2)))

  -- builtin preconditions: a fixed-width shift count is 0 <= k < width,
  -- proved at compile time; no run-time tier, so unproved is refused
  let shifts = unlines
        [ "lit x = I32.shl x 31."
        , "over x = I32.shl x 32."
        , "neg x = I64.shr x -1."
        , "wide x = I64.shrU x 63."
        , "guarded x k = case k >= 0 and k < 32 of True -> I32.shrU x k | False -> x."
        , "stated : I32 -> (k : Int | 0 <= k and k < 32) -> I32."
        , "stated x k = I32.shr x k."
        , "free x k = I32.shl x k."
        , "piped x k = x |> I32.shl k."
        , "value u = List.map (I32.shl u) [1]."
        , "rot x k = I32.rotl x k."
        ]
  expect "a literal count in range is proved" [Discharged] (statusOf shifts "lit" "I32.shl")
  expect "a count of the width is refused" [Refuted] (statusOf shifts "over" "I32.shl")
  expect "a negative count is refused" [Refuted] (statusOf shifts "neg" "I64.shr")
  expect "I64 allows 63" [Discharged] (statusOf shifts "wide" "I64.shrU")
  expect "a case proves the count" [Discharged] (statusOf shifts "guarded" "I32.shrU")
  expect "the caller's precondition proves the count" [Discharged] (statusOf shifts "stated" "I32.shr")
  expect "an unknown count is not proved" [Unproved] (statusOf shifts "free" "I32.shl")
  expect "|> supplies the count" [Unproved] (statusOf shifts "piped" "I32.shl")
  expect "a partial application without the count is not proved" [Unproved] (statusOf shifts "value" "I32.shl")
  expect "rotations have no count precondition" [] (statusOf shifts "rot" "I32.rotl")
  check "an unproved builtin precondition is an error"
    (any ("I32.shl requires" `isInfixOf`) (refusals ChecksAtRunTime (notes shifts)))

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
        [ "Pos = Refine (n : Int | n > 0)."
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

  -- refined results: a postcondition, checked at each return (A5)
  let post = unlines
        [ "Pos = Refine (n : Int | n > 0)."
        , "Nat = Refine (n : Int | n >= 0)."
        , "one : Int -> Pos."
        , "one x = 1."
        , "clampN : Int -> Nat."
        , "clampN n | n < 0 = 0."
        , "clampN n = n."
        , "succN : Nat -> Pos."
        , "succN n = n + 1."
        , "raw : Int -> Pos."
        , "raw x = x."
        , "zero : Int -> Pos."
        , "zero x = 0."
        , "countdown : Int -> Pos."
        , "countdown n = if n > 1 then countdown (n - 1) else 1."
        , "double : Pos -> Int."
        , "double n = n * 2."
        , "useOne x =\n  k = one x;\n  double k."
        , "useRaw x = double (raw x)."
        , "Box = Type (BoxPos Pos)."
        , "boxed x = BoxPos (raw x)."
        , "shadow raw x = double (raw x)."
        , "same : (a : Int) -> (b : Int | b == a) -> Int."
        , "same a b = a."
        , "twice x = same (raw x) (raw x)."
        , "partialOne = one."
        ]
  expect "a literal return is proved" [Discharged] (statusOf post "one" "ensures")
  expect "each return is settled with its arm's facts" [Discharged, Discharged] (statusOf post "clampN" "ensures")
  expect "a returned offset is proved from a precondition" [Discharged] (statusOf post "succN" "ensures")
  expect "an unproved return is one check" [RuntimeCheck] (statusOf post "raw" "ensures")
  expect "a provably false return is refused" [Refuted] (statusOf post "zero" "ensures")
  expect "a tail call to itself is not re-checked" [Discharged] (statusOf post "countdown" "ensures")
  expect "a bound result is a fact at the call site" [Discharged] (statusOf post "useOne" "double")
  expect "a checked producer discharges the nested consumer" [Discharged] (statusOf post "useRaw" "double")
  expect "a nested result proves a constructor field" [Discharged] (statusOf post "boxed" "BoxPos")
  expect "two evaluations are distinct" [RuntimeCheck] (statusOf post "twice" "same")
  expect "a shadowed producer has no global postcondition" [RuntimeCheck] (statusOf post "shadow" "double")
  check "a refined result expands to its base type" (not ("TCon \"Pos\"" `isInfixOf` show (expanded post)))
  let postTops = let ts = expanded post in snd (applyPreconds (preTable ts) (preInts ts) ts)
  check "the run-time check blames the function"
    (any (\t -> case t of TBind "raw" _ _ body -> "postcondition violated: raw ensures" `isInfixOf` show body; _ -> False) postTops)
  check "a partial application is not a call site fact"
    (M.member "one" (piPosts (preInts (expanded post))))

  -- a provably false length obligation is refused
  expect "an index at the length is refused" [Refuted]
    (statusOf (at ++ "past xs = at xs (listLen xs).\n") "past" "at")

  -- length functions: any definition that computes a length counts
  let spellings = unlines
        [ at
        , "lenA : List Int -> Int."
        , "lenA xs = listLen xs."
        , "lenB = fn l -> listLen l."
        , "countGo : (xs : List Int | measure xs) -> Int -> Int."
        , "countGo xs n = case xs of Nil -> n | _ :: r -> countGo r (n + 1)."
        , "lenC xs = countGo xs 0."
        , "notLen xs = listLen xs + 1."
        , "viaA xs = if lenA xs > 2 then at xs 2 else 0."
        , "viaB xs = if lenB xs > 2 then at xs 2 else 0."
        , "viaC xs =\n  n = lenC xs;\n  if n > 0 then at xs (n - 1) else 0."
        , "viaNot xs = if notLen xs > 2 then at xs 2 else 0."
        ]
      lens = piLens (preInts (tops spellings))
  check ("length functions are recognised: " ++ show lens)
    (all (`elem` [("lenA", "listLen"), ("lenB", "listLen"), ("lenC", "listLen")]) [(k, v) | (k, v) <- M.toList lens, k /= "notLen"]
      && M.notMember "notLen" lens && M.size lens == 3)
  expect "a wrapper around listLen is a length" [Discharged] (statusOf spellings "viaA" "at")
  expect "a lambda around listLen is a length" [Discharged] (statusOf spellings "viaB" "at")
  expect "a counting loop from 0 is a length" [Discharged] (statusOf spellings "viaC" "at")
  expect "a function that is not a length proves nothing" [RuntimeCheck] (statusOf spellings "viaNot" "at")

  -- a predicate may name a later parameter; a partial application defers it
  let later = unlines
        [ "byteAt : (i : Int | i >= 0 and i < len s) -> (s : String) -> Int."
        , "byteAt i s = String.at s i."
        , "first s = if String.len s > 0 then byteAt 0 s else 0."
        , "partial = byteAt 5."
        ]
  expect "a later parameter is substituted" [Discharged] (statusOf later "first" "byteAt")
  expect "a partial application leaves the check to the entry" [RuntimeCheck] (statusOf later "partial" "byteAt")
  let laterTops = let ts = expanded later in snd (applyPreconds (preTable ts) (preInts ts) ts)
  check "the entry for one supplied argument checks the deferred slot"
    (any (\t -> case t of TBind "$precond1.byteAt" _ _ body -> "precondition violated" `isInfixOf` show body; _ -> False) laterTops)

  -- reaching a clause means the earlier clauses' guards were false
  let cash = unlines
        [ "difference : (left : Int | left >= 0) -> (right : Int | right >= 0 and right <= left) -> Int."
        , "difference left right = left - right."
        , "cash total tendered | total < 0 or tendered < 0 = 0."
        , "cash t paid | paid < t = difference t paid."
        , "cash total tendered = difference tendered total."
        , "both a b | a < 0, b < 0 = 0."
        , "both a b = difference a b."
        , "shaped (Some a) b | a < 0 = 0."
        , "shaped a b = difference a b."
        ]
  expect "earlier guards hold negated, renamed by position" (replicate 4 Discharged) (statusOf cash "cash" "difference")
  expect "a guard list (a conjunction) gives nothing" [RuntimeCheck, RuntimeCheck] (statusOf cash "both" "difference")
  expect "an earlier clause with a constructor pattern gives nothing" [RuntimeCheck, RuntimeCheck] (statusOf cash "shaped" "difference")

  -- a conditional is settled choice by choice, a sum by its terms' bounds,
  -- and a name defined as a constant is its value
  let shapes = unlines
        [ "byte : (n : Int | n >= 0 and n <= 255) -> Int."
        , "byte n = n."
        , "clamped x = byte (if x < 0 then 0 else if x > 255 then 255 else x)."
        , "halfClamped x = byte (if x < 0 then 0 else x)."
        , "never u = byte (if u == 1 then 300 else 400)."
        , "picked u =\n  scale = if u == 1 then 2 else if u == 2 then 4 else 8;\n  100 / scale."
        , "holed u =\n  scale = if u == 1 then 2 else 0;\n  100 / scale."
        , "nibble : (n : Int | n >= 0 and n <= 15) -> Int."
        , "nibble n = byte (16 * n + n)."
        , "wider : (n : Int | n >= 0 and n <= 16) -> Int."
        , "wider n = byte (16 * n + n)."
        , "outside n = if n < 0 or n > 255 then 0 else byte n."
        , "neither n = if n < 0 and n > 255 then 0 else byte n."
        , "limit = top + 1."
        , "top = BITSHIFTL 1 8 - 1."
        , "named n = if n >= 0 and n < limit then byte n else n / limit."
        , "local n limit = n / limit."
        , "none = 5 - 5."
        , "byNone n = n / none."
        , "circle = ring + 1."
        , "ring = circle - 1."
        , "round n = n / circle."
        ]
      shape = statusOf shapes
  expect "each choice is in range" [Discharged] (shape "clamped" "byte")
  expect "one choice is not" [RuntimeCheck] (shape "halfClamped" "byte")
  expect "no choice is" [Refuted] (shape "never" "byte")
  expect "a name chosen from nonzero constants divides" [Discharged] (shape "picked" "(/)")
  expect "one of them is 0" [BuiltinTrap] (shape "holed" "(/)")
  expect "17 * 15 is 255" [Discharged] (shape "nibble" "byte")
  expect "17 * 16 is not" [RuntimeCheck] (shape "wider" "byte")
  expect "past `a or b`, neither holds" [Discharged] (shape "outside" "byte")
  expect "past `a and b`, nothing is known" [RuntimeCheck] (shape "neither" "byte")
  expect "a constant bounds a call" [Discharged] (shape "named" "byte")
  expect "and divides" [Discharged] (shape "named" "(/)")
  expect "a parameter of its name does not" [BuiltinTrap] (shape "local" "(/)")
  expect "a constant 0 is refused" [Refuted] (shape "byNone" "(/)")
  expect "names defined by each other are no constants" [BuiltinTrap] (shape "round" "(/)")

  -- the built-ins that trap, and the profile with no run-time check
  -- (v1.0 semantics section 7 rule 3)
  let builtins = unlines
        [ "bit a i = I32.testBit a i."
        , "bitOf a i = if i >= 0 and i < 32 then I32.testBit a i else False."
        , "unsigned a b = I64.divU a b."
        , "up a k = BITSHIFTL a k."
        , "down a = BITSHIFTR a 3."
        , "asValue = Int.mod."
        , "quotient a b = a / b."
        ]
      strict = refusals ProvedOnly (notes builtins)
      marked mode = show (snd (applyPreconds M.empty ((preInts ts) {piMark = mode}) ts)) where ts = expanded builtins
  expect "a bit number is checked at run time" [BuiltinTrap] (statusOf builtins "bit" "I32.testBit")
  expect "or proved" [Discharged] (statusOf builtins "bitOf" "I32.testBit")
  expect "a fixed-width divisor" [BuiltinTrap] (statusOf builtins "unsigned" "I64.divU")
  expect "an Int shift's count" [BuiltinTrap] (statusOf builtins "up" "BITSHIFTL")
  expect "a literal count" [Discharged] (statusOf builtins "down" "BITSHIFTR")
  expect "a division as a value" [BuiltinTrap] (statusOf builtins "asValue" "Int.mod")
  check "above Builtin none of them is refused" (null (refusals ChecksAtRunTime (notes builtins)))
  check ("Builtin refuses each, but leaves / to its operands' type: " ++ show strict)
    (length strict == 4 && not (any ("(/)" `isInfixOf`) strict) && all ("in " `isPrefixOf`) strict)
  check "an open division is marked for inference only when asked"
    (openDivision `isInfixOf` marked True && not (openDivision `isInfixOf` marked False))
  check "a refusal names the function to state the precondition on"
    ("state it as a precondition of quotient" `isInfixOf` divisionRefusal "quotient" "/")

  -- validation
  let refusedWith label src needle =
        check (label ++ ": " ++ show (errors src)) (any (needle `isInfixOf`) (errors src))
  refusedWith "an unknown name is not in scope"
    "f : (i : Int | i < len ys) -> (xs : List Int) -> Int.\nf a b = 0.\n" "free predicate names"
  refusedWith "a literal must fit the parameter's width"
    "f : (k : I32 | k < 3000000000) -> I32.\nf k = k.\n" "does not fit I32"
  refusedWith "a length cannot be compared with a fixed-width value"
    "f : (xs : List Int) -> (k : I32 | k < len xs) -> I32.\nf xs k = k.\n" "len is an Int"
  refusedWith "a refined alias inside a result type is refused"
    "Pos = Refine (n : Int | n > 0).\nf : Int -> List Pos.\nf x = [x].\n" "inside the result type of f"
  check "a refined alias as a result is allowed (a postcondition)"
    (null (errors "Pos = Refine (n : Int | n > 0).\nf : Int -> Pos.\nf x = x.\n"))
  refusedWith "a refined alias inside a type is refused"
    "Pos = Refine (n : Int | n > 0).\nf : List Pos -> Int.\nf x = 1.\n" "inside a parameter type of f"
  check "a refined alias as a constructor field is allowed (A4)"
    (null (errors "Pos = Refine (n : Int | n > 0).\nW = Type (W Pos | Z).\nmk : Int -> W.\nmk x = W x.\n"))
  -- the fields that can hold the integer itself: both ends known, inside a
  -- tagged word. Reading a wider range than the predicate allows is safe, a
  -- narrower one would let the code generator drop a check that is needed
  let small = (-(2 ^ (62 :: Int)), 2 ^ (62 :: Int) - 1) :: (Integer, Integer)
      fieldsOf range predicate =
        refinedIntFields range (tops ("R = Refine (n : Int | " ++ predicate ++ ").\nW = Type (Z | W String R Int R).\n"))
      both lo hi = M.fromList [("W", [(1, (lo, hi)), (3, (lo, hi))])]
      ranges label range predicate want =
        check ("field range, " ++ label ++ ": " ++ show (fieldsOf range predicate)) (fieldsOf range predicate == want)
  ranges "two ends" small "n >= 0 and n <= 100" (both 0 100)
  ranges "strict ends, constant first" small "0 < n and 10 > n" (both 1 9)
  ranges "one value" small "n == 7" (both 7 7)
  ranges "a part it does not read leaves the range wider" small "n >= -5 and n <= 5 and n != 0 and n % 2 == 1" (both (-5) 5)
  ranges "one end" small "n > 0" M.empty
  ranges "either of two ranges" small "(n >= 0 and n <= 3) or (n >= 90 and n <= 99)" M.empty
  ranges "no value at all" small "n > 5 and n < 3" M.empty
  ranges "the whole small range" small "n >= -4611686018427387904 and n <= 4611686018427387903" (uncurry both small)
  ranges "one past the small range" small "n >= 0 and n <= 4611686018427387904" M.empty
  ranges "past a 32-bit target's" (-(2 ^ (30 :: Int)), 2 ^ (30 :: Int) - 1) "n >= 0 and n <= 1073741824" M.empty
  check "a refined String is no integer field"
    (M.null (refinedIntFields small (tops "Q = Refine (q : String | len q >= 1 and len q <= 9).\nW = Type (W Q).\n")))
  refusedWith "a refined alias inside a constructor field's type is refused"
    "Pos = Refine (n : Int | n > 0).\nW = Type (W (List Pos)).\n" "in a constructor of W"
  refusedWith "a refined alias as a record field is still refused"
    "Pos = Refine (n : Int | n > 0).\nR = Record { k : Pos }.\n" "use a constructor field instead, e.g. `R = Type (R Pos)`"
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
  -- Facts for the code generator (docs/2026-12-01-ASSUME-FACTS.md): the
  -- rewritten program states what the pass knows, where it knows it.
  let rewritten mode src = let ts = expanded src in show (snd (applyPreconds (preTable ts) ((preInts ts) {piAssume = mode}) ts))
      count needle text = length (filter (needle `isPrefixOf`) (tails text))
      -- the failing arm of an assumption: two adjacent literal segments
      assumed = count "SStrI [SegStr \"\",SegStr"
      half = "half : (n : Int | n > 0 and n < 100) -> Int.\nhalf n = n / 2.\nmain = half 8.\n"
  check "nothing is stated unless asked" (assumed (rewritten False half) == 0)
  check "a function states each conjunct of its own precondition at entry" (assumed (rewritten True half) == 2)
  check "a length walks the list: it stays with the prover"
    (assumed (rewritten True "f : (xs : List Int) -> (i : Int | i >= 0 and i < len xs) -> Int.\nf xs i = i.\n") == 1)
  check "a predicate over an earlier parameter is stated with this clause's names"
    (assumed (rewritten True "f : (lo : Int) -> (hi : Int | hi >= lo) -> Int.\nf a b = b - a.\n") == 1
      && count "SBin \">=\" (SVar \"b\") (SVar \"a\")" (rewritten True "f : (lo : Int) -> (hi : Int | hi >= lo) -> Int.\nf a b = b - a.\n") >= 1)
  check "a parameter that is not a plain name states nothing"
    (assumed (rewritten True "f : (n : Int | n > 0) -> Int.\nf 1 = 1.\nf _ = 2.\n") == 0)
  check "a fixed-width predicate is stated with that width's literals"
    (assumed (rewritten True "f : (k : I32 | k > 0) -> I32.\nf k = k.\n") == 1)
  check "a proved require is stated in place of the unit"
    (assumed (rewritten True "f : Int -> Int.\nf n | n > 3 =\n  _ = require (n > 1) \"n\";\n  n.\nf n = 0.\n") == 1)
  check "a String's length is stated: it is one load"
    (assumed (rewritten True "f : (i : Int | i >= 0 and i < len s) -> (s : String) -> Int.\nf i s = i.\n") == 2)
  check "a parameter named strlen no longer shadows String.len"
    (assumed (rewritten True "f : (i : Int | i >= 0 and i < len s) -> (s : String) -> (strlen : Int) -> Int.\nf i s strlen = i.\n") == 2)
  check "an unproved require is a real check, not an assumption"
    (assumed (rewritten True "f : Int -> Int.\nf n =\n  _ = require (n > 1) \"n\";\n  n.\n") == 0)
  check "a local binding named error hides the builtin: nothing is stated"
    (assumed (rewritten True "f : (n : Int | n > 0) -> (error : Int) -> Int.\nf n error = n.\n") == 0)
  -- A local value's right side uses the previous meaning of its name: the
  -- contracted function's, or a parameter's with what is known about it.
  let half = "half : (n : Int | n > 0) -> Int.\nhalf n = n / 2.\n"
      calls body = statusOf (half ++ body) "g" "half"
  expect "a value named like the function it calls" [Refuted] (calls "g u =\n  half = half 0;\n  half.\n")
  expect "a value named like the argument" [Discharged] (calls "g n | n > 0 = (n = half n; n).\ng n = 0.\n")
  expect "after it the name is the new value" [Discharged, RuntimeCheck] (calls "g n | n > 0 = (n = half n; half n).\ng n = 0.\n")
  expect "a local function of the name is not the contracted one" [] (calls "g u =\n  half n = if n > 9 then n else half (n + 1);\n  half 0.\n")
  expect "nor is a lambda" [] (calls "g u =\n  half = fn n -> if n > 9 then n else half (n + 1);\n  half 0.\n")
  expect "nothing is known of a local function's parameter" [RuntimeCheck] (calls "g n | n > 0 = (go n = half n; go (0 - n)).\ng n = 0.\n")
  -- What a known value, a literal's length or the tests around it switch off asks
  -- for nothing, in Builtin either (section 7 rule 2: false where it is reached).
  let quiet body = refusals ProvedOnly (notes (half ++ body))
      loud body = refusals ChecksAtRunTime (notes (half ++ body))
  mapM_ (\(label, body) -> check ("nothing is asked where " ++ label ++ ": " ++ show (quiet body)) (null (quiet body)))
    [ ("the test is False", "g n = if False then half 0 else n.\n")
    , ("a constant switches it off", "chunk = 0.\ng n = if chunk > 0 then half chunk else n.\n")
    , ("a literal is too short", "g n = xs = [n, 2]; if listLen xs == 3 then xs ! 2 else n.\n")
    , ("two tests contradict each other", "g n = if n > 5 then (if n < 3 then half 0 else n) else n.\n")
    ]
  mapM_ (\(label, body) -> check ("refused where " ++ label) (not (null (loud body))))
    [ ("both tests can hold", "g n = if n > 5 then (if n < 9 then half 0 else n) else n.\n")
    , ("the literal is that long", "g n = xs = [n, 2, 3]; if listLen xs == 3 then xs ! 3 else n.\n")
    ]
  -- NaN is neither below a number nor at least it
  let floats = "atMost : (a : F64) -> (b : F64 | b <= a) -> Bool.\natMost a b = b <= a.\ng : F64 -> F64 -> Bool.\n"
      reached body = statusOf (floats ++ body) "g" "atMost"
  expect "a failed `<` proves nothing of floats" [RuntimeCheck] (reached "g x y = if x < y then False else atMost x y.\n")
  expect "a float need not be at most itself" [RuntimeCheck] (reached "g x y = atMost x x.\n")
  expect "a comparison that held does prove" [Discharged] (reached "g x y = if y <= x then atMost x y else False.\n")
  -- Sol's `List.len` counts with a fold; a `foldl` the program defines may be anything
  let counting = "count xs = foldl (fn n e -> n + 1) 0 xs.\n" ++ at ++ "g xs i = if i >= 0 and i < count xs then at xs i else 0.\n"
  expect "a fold that counts is a length" [Discharged] (statusOf counting "g" "at")
  expect "unless `foldl` is the program's own" [RuntimeCheck] (statusOf (counting ++ "foldl f z xs = z.\n") "g" "at")
  -- An index is in range where the facts put it there (nothing is noted), refused
  -- where they put it outside, and otherwise tested at run time and listed
  -- (decided 2026-12-25). The facts are the
  -- tests on the way to it, whether an `if`, an arm, or the left of an `and` or `or`.
  let placed body = let ts = expanded body in
        [pnStatus n | n <- fst (applyPreconds (preTable ts) (preInts ts) {piMark = True} ts), pnCallee n `elem` ["String.at", "Vector.get", "Vector.set", "(!)"]]
      places want = mapM_ (\body -> expect ("an index: " ++ body) want (placed body))
  places []
    [ "f s = String.len s > 0 and String.at s 0 == 3."
    , "f s = String.len s == 8 and String.at s 5 == 3 and String.at s 7 == 46."
    , "f s = String.len s == 0 or String.at s 0 == 3."
    , "f s = not (String.len s == 0) and String.at s 0 == 3."
    , "f s = if s == \"\" then 0 else String.at s 0."
    , "f s = if s != \"\" then String.at s (String.len s - 1) else 0."
    , "f s =\n  k = String.len s;\n  if k > 0 then String.at s (k - 1) else 0."
    , "f s i = if i >= 0 and i + 1 < String.len s then String.at s i + String.at s (i + 1) else 0."
    , "f s = case String.len s of 0 -> 0 | _ -> String.at s 0."
    , "f s = case String.len s of 0 -> 0 | k -> String.at s (k - 1)."
    , "f s = case String.len s of 3 -> String.at s 2 | _ -> 0."
    , "f s = case s of \"\" -> 0 | _ -> String.at s 0."
    , "f s = case s of \"ab\" -> String.at s 1 | _ -> 0."
    , "f v = if Vector.len v > 2 then Vector.get 2 v else 0."
    , "f v i = if i >= 0 and i < Vector.len v then Vector.set i 9 v else v."
    , "f i = if i >= 0 and i < 3 then [1,2,3] ! i else 0."
    -- never reached: a length is not negative
    , "f s = if String.len s < 0 then String.at s 5 else 0."
    ]
  places [IndexTrap]
    [ "f s i = if i < String.len s then String.at s i else 0."
    , "f s i = if i >= 0 then String.at s i else 0."
    , "f s t = String.len s > 0 and String.at t 0 == 3."
    , "f s = case String.len s of 1 -> 0 | _ -> String.at s 0."
    , "f s = case s of \"a\" -> 0 | _ -> String.at s 0."
    -- the first arm may be passed over because of its guard
    , "f s b = case s of \"\" when b -> 0 | _ -> String.at s 0."
    , "f s b = if not (String.len s == 0 and b) then String.at s 0 else 0."
    -- another value of the name
    , "f s =\n  k = String.len s;\n  if k > 0 then (s = \"x\"; String.at s (k - 1)) else 0."
    , "f s o = if String.len s > 0 then (case o of Some s -> String.at s 0 | None -> 0) else 0."
    , "f s = if String.len s > 0 then (g s = String.at s 0; g \"\") else 0."
    ]
  places [Refuted]
    [ "f s i = if i >= String.len s then String.at s i else 0."
    , "f s i = if i < 0 then String.at s i else 0."
    , "f s = String.at s (String.len s)."
    , "f s = String.len s > 0 or String.at s 0 == 3."
    , "f s = case s of \"ab\" -> String.at s 2 | _ -> 0."
    , "f i = if i > 2 then [1,2,3] ! i else 0."
    ]
  -- "@34~" is the offset of the `then` branch, the nearest source mark around
  -- the call; `g` has one clause and no statement, so it has none.
  check "a refused index says what it needs, what it was given and where"
    (refusals ChecksAtRunTime (notes "f s i = if i >= String.len s then String.at s (i + 1) else 0.\ng u = [1,2] ! 5.")
      == ["in f: @34~ `String.at` requires `i >= 0 and i < len s`, which is false here: this call passes `i + 1` for `i`.", "in g: `(!)` requires `i >= 0 and i < 2`, which is false here: this call passes `5` for `i`."])
  -- catches: an open index that is not listed, or that Builtin refuses before the
  -- std modules it compiles are free of them (docs/2026-12-25-INDEXING-DECISION.md)
  check "an open index says what it needs"
    ([(pnCaller n, pnCallee n, pnPred n) | n <- notes "f s i = String.at s i.\ng xs i = xs ! i.\nh v i = Vector.Lin.get i v.", pnStatus n == IndexTrap]
      == [("f", "String.at", "i >= 0 and i < len s"), ("g", "(!)", "i >= 0 and i < len xs"), ("h", "Vector.Lin.get", "i >= 0 and i < its length")])
  check "and is refused in no profile yet" (all (\tier -> null (refusals tier (notes "f s i = String.at s i."))) [ChecksAtRunTime, ProvedOnly])
  -- the same facts for a divisor and for a contract of the program's own
  let guarded body = [pnStatus n | n <- notes (half ++ body), pnCaller n == "g"]
  mapM_ (\body -> expect ("known by the test beside it: " ++ body) [Discharged] (guarded body))
    [ "g x = x != 0 and 100 / x > 5."
    , "g x = x == 0 or 100 / x > 5."
    , "g x = not (x == 0) and 100 / x > 5."
    , "g x = case x of 0 -> 0 | _ -> 100 / x."
    , "g x = x > 0 and half x == 3."
    , "g x = x <= 0 or half x == 3."
    ]
  expect "past `x != 0 or`, x is 0" [Refuted] (guarded "g x = x != 0 or 100 / x > 5.")
  expect "past `x > 1 or`, x may be 0" [BuiltinTrap] (guarded "g x = x > 1 or 100 / x > 5.")
  putStrLn "preconditions: all cases pass"
