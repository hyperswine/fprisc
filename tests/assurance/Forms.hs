-- Intent: the table of forms the typed generator builds programs from. Each row
-- gives a form's type, its parts, how it is written and what it means, the last
-- in plain Haskell on values: nothing here may ask the compiler or a library of
-- the language what the answer is. To cover a new form, add a row.
--
-- A slot of kind A is worked out before the form, in slot order, so a row whose
-- text works its parts out in another order takes them as Code and runs them
-- itself. A callback is Fun only where the library promises to call it on each
-- element, in order, as far as it goes; otherwise it is Calm.
module Forms (rows, viewer) where

import Data.Bits (complement, popCount, shiftL, shiftR, xor, (.&.), (.|.))
import Data.Char (chr, digitToInt, isDigit, ord, toLower, toUpper)
import Data.List (foldl', intercalate, isPrefixOf, isSuffixOf, sortBy)
import qualified Data.Map.Strict as Map
import Data.Ord (comparing)
import GHC.Float (castDoubleToWord64, castWord64ToDouble, double2Float, float2Double)
import Numeric (showHex)
import Terms

a, b, c :: Ty
a = TV 0
b = TV 1
c = TV 2

row :: String -> String -> Ty -> [Slot] -> String -> ([Got] -> Eval Value) -> Row
row n f o is t m = Row n f o is t [] m False Everywhere

risky, onlyNative :: Row -> Row
risky r = r { can = True }
onlyNative r = r { runs = NativeOnly }

with :: [String] -> Row -> Row
with ds r = r { defs = ds }

-- a row whose parts are all worked out first and whose meaning is a function
plain :: String -> String -> Ty -> [Slot] -> String -> ([Value] -> Value) -> Row
plain n f o is t m = row n f o is t (pure . m . map known)
  where
    known (V v) = v
    known (K i) = N i
    known (Word w) = T w
    known _ = error ("code in a plain row: " ++ n)

arm, fun, only, calmly, closed :: [Ty] -> Ty -> Slot
arm = Code Arm
fun = Code Fun
only = Code Plain
calmly = Code Calm
closed = Code Closed

list, opt, vec, hmap, smap :: Ty -> Ty
list = TList
opt = TOpt
vec = TVec
hmap = TMap
smap = TSorted

truth :: Value -> Bool
truth (B t) = t
truth v = error ("not a truth value: " ++ show v)

holds :: Eval Value -> Eval Bool
holds = fmap truth

-- how a value of a type that does not print is looked at
viewer :: Ty -> Maybe Row
viewer t = lookup (case t of { TMap _ -> "map-entries"; TSorted _ -> "sorted-entries"; TVec _ -> "vector-to-list"
                             ; TI32 -> "i32-to-int"; TI64 -> "i64-to-int"; TF64 -> "float-scaled"; _ -> "" })
                  [(name r, r) | r <- rows]

rows :: [Row]
rows = concat [control, patterns, functions, ints, strings, lists, options, records, maps, sorted, vectors, linear, floats, widths, codecs, effectful, actors]

-- ---- control -----------------------------------------------------------------

control :: [Row]
control =
  [ row "if" "control" a [A TBool, arm [] a, arm [] a] "if $0 then $1 else $2"
      (\[V p, Do t, Do e] -> if truth p then t [] else e [])
  , row "let" "control" b [A a, arm [a] b] "$1a = $0; $1" (\[V v, Do f] -> f [v])
  , row "let-pair" "control" c [A (TPair a b), arm [a, b] c] "($1a, $1b) = $0; $1" (\[V (P v w), Do f] -> f [v, w])
  , row "let-tuple" "control" c [A a, A b, arm [a, b] c] "($2a, $2b) = ($0, $1); $2" (\[V v, V w, Do f] -> f [v, w])
  , row "local-function" "control" (TPair b b) [Code Local [a] b, arm [] a, arm [] a] "go$u $0a = $0; (go$u $1, go$u $2)" twiceOver
  , row "local-lambda" "control" (TPair b b) [Code Local [a] b, arm [] a, arm [] a] "go$u = (fn $0a -> $0); (go$u $1, go$u $2)" twiceOver
  , row "lambda-applied" "control" b [fun [a] b, A a] "$0 $1" (\[Do f, V v] -> f [v])
  , row "dead-value" "control" b [A a, arm [] b] "_ = $0; $1" (\[_, Do f] -> f [])
  , row "dead-name" "control" b [A a, arm [] b] "unused$u = $0; $1" (\[_, Do f] -> f [])
  , row "and" "control" TBool [A TBool, arm [] TBool] "$0 and $1" (\[V p, Do q] -> if truth p then q [] else pure (B False))
  , row "or" "control" TBool [A TBool, arm [] TBool] "$0 or $1" (\[V p, Do q] -> if truth p then pure (B True) else q [])
  , plain "not" "control" TBool [A TBool] "not $0" (\[B p] -> B (not p))
  , risky (row "stop" "control" a [Num 0 999] "error \"trap:$0;\"" (\[K n] -> stop (Trap (show n))))
  , risky (row "stop-if" "control" a [A TBool, Num 0 999, arm [] a] "if $0 then error \"trap:$1;\" else $2"
      (\[V p, K n, Do e] -> if truth p then stop (Trap (show n)) else e []))
  , row "pipe" "control" b [A a, fun [a] b] "$0 |> $1" (\[V v, Do f] -> f [v])
  , plain "same" "control" a [A a] "H.same $0" (\[v] -> v)
  ]
  where twiceOver [Do f, Do p, Do q] = do { v <- p []; r <- f [v]; w <- q []; s <- f [w]; pure (P r s) }
        twiceOver _ = error "twiceOver"

-- ---- patterns ----------------------------------------------------------------

patterns :: [Row]
patterns =
  [ row "case-option" "pattern" b [A (opt a), arm [a] b, arm [] b] "case $0 of Some $1a -> $1 | None -> $2"
      (\[V m, Do f, Do z] -> case m of C "Some" [v] -> f [v]; _ -> z [])
  , row "case-list" "pattern" b [A (list a), arm [a, list a] b, arm [] b] "case $0 of $1a :: $1b -> $1 | [] -> $2"
      (\[V (L vs), Do f, Do z] -> case vs of v : rest -> f [v, L rest]; [] -> z [])
  , row "case-list-deep" "pattern" b [A (list a), arm [] b, arm [a] b, arm [a, a, list a] b]
      "case $0 of [] -> $1 | [$2a] -> $2 | $3a :: $3b :: $3c -> $3"
      (\[V (L vs), Do z, Do one, Do more] -> case vs of [] -> z []; [v] -> one [v]; v : w : rest -> more [v, w, L rest])
  , row "case-int" "pattern" b [A TInt, arm [] b, arm [] b, arm [TInt] b] "case $0 of 0 -> $1 | 1 | 5 -> $2 | $3a -> $3"
      (\[V n, Do p, Do q, Do r] -> case n of N 0 -> p []; N 1 -> q []; N 5 -> q []; _ -> r [n])
  , row "case-text" "pattern" b [A TText, arm [] b, arm [] b, arm [TText] b] "case $0 of \"\" -> $1 | \"a\" | \"ab\" -> $2 | $3a -> $3"
      (\[V s, Do p, Do q, Do r] -> case s of T "" -> p []; T "a" -> q []; T "ab" -> q []; _ -> r [s])
  , row "case-shape" "pattern" b [A TShape, arm [] b, arm [TInt] b, arm [TInt, list TInt] b, arm [TText, TBool] b]
      "case $0 of H.Dot -> $1 | H.Bar $2a -> $2 | H.Box $3a $3b -> $3 | H.Tag $4a $4b -> $4"
      (\[V (C k vs), Do dot, Do bar, Do box, Do tag] -> (case k of "Dot" -> dot; "Bar" -> bar; "Box" -> box; _ -> tag) vs)
  , row "case-bools" "pattern" b [A TBool, A TBool, arm [] b, arm [] b, arm [] b]
      "case ($0, $1) of (True, True) -> $2 | (True, False) | (False, True) -> $3 | _ -> $4"
      (\[V p, V q, Do both, Do one, Do neither] -> case (truth p, truth q) of (True, True) -> both []; (False, False) -> neither []; _ -> one [])
  , row "case-nested" "pattern" c [A (opt (TPair a (opt b))), arm [a, b] c, arm [a] c, arm [] c]
      "case $0 of Some ($1a, Some $1b) -> $1 | Some ($2a, None) -> $2 | None -> $3"
      (\[V m, Do f, Do g, Do z] -> case m of C "Some" [P v (C "Some" [w])] -> f [v, w]; C "Some" [P v _] -> g [v]; _ -> z [])
  , row "case-pair" "pattern" c [A (opt a), A (list b), arm [a, b] c, arm [] c, arm [] c]
      "case ($0, $1) of (Some $2a, $2b :: _) -> $2 | (None, []) -> $3 | _ -> $4"
      (\[V m, V (L vs), Do f, Do z, Do other] -> case (m, vs) of (C "Some" [v], w : _) -> f [v, w]; (C "None" [], []) -> z []; _ -> other [])
  , row "case-when" "pattern" b [A TShape, arm [TInt] TBool, Also 1 b, arm [TBool] b, arm [] b]
      "case $0 of H.Bar $1a when $1 -> $2 | H.Tag _ $3a when $3a -> $3 | _ -> $4"
      (\[V s, Do g, Do f, Do h, Do z] -> case s of
          C "Bar" [v] -> holds (g [v]) >>= \ok -> if ok then f [v] else z []
          C "Tag" [_, v] | truth v -> h [v]
          _ -> z [])
  , row "case-when-int" "pattern" b [A TInt, arm [TInt] TBool, Also 1 b, arm [] b, arm [TInt] b]
      "case $0 of $1a when $1 -> $2 | 0 -> $3 | $4a -> $4"
      (\[V n, Do g, Do f, Do z, Do h] -> holds (g [n]) >>= \ok -> if ok then f [n] else if n == N 0 then z [] else h [n])
  , row "case-as" "pattern" b [A (list a), arm [a, list a] b, arm [] b] "case $0 of ($1a :: _) as $1b -> $1 | [] -> $2"
      (\[V (L vs), Do f, Do z] -> case vs of v : _ -> f [v, L vs]; [] -> z [])
  , row "case-or-binds" "pattern" b [A TShape, arm [TInt] b, arm [] b] "case $0 of H.Bar $1a | H.Box $1a _ -> $1 | _ -> $2"
      (\[V (C k vs), Do f, Do z] -> if k `elem` ["Bar", "Box"] then f (take 1 vs) else z [])
  , row "let-fields" "pattern" b [A TRow, arm [TInt, TText] b] "{count, name} = $0; $1a = count; $1b = name; $1"
      (\[V (R n s), Do f] -> f [N n, T s])
  ]

-- ---- functions ---------------------------------------------------------------

functions :: [Row]
functions =
  [ row "call" "function" b [Code Top [a] b, A a] "$0 $1" (\[Do f, V v] -> f [v])
  , row "call-two" "function" c [Code Top [a, b] c, A a, A b] "$0 $1 $2" (\[Do f, V v, V w] -> f [v, w])
  , with ["f$u : Int -> $T0 .", "f$u 0 = $1.", "f$u $2a | $2 = $3.", "f$u $4a = $4."]
      (row "clauses-int" "function" a [A TInt, closed [] a, closed [TInt] TBool, Also 2 a, closed [TInt] a] "f$u $0"
        (\[V n, Do z, Do g, Do f, Do h] -> if n == N 0 then z [] else holds (g [n]) >>= \ok -> if ok then f [n] else h [n]))
  , with ["f$u : H.Shape -> $T0 .", "f$u H.Dot = $1.", "f$u (H.Bar $2a) | $2a > 2 = $2.", "f$u $3a = $3."]
      (row "clauses-shape" "function" a [A TShape, closed [] a, closed [TInt] a, closed [TShape] a] "f$u $0"
        (\[V s, Do z, Do f, Do h] -> case s of C "Dot" [] -> z []; C "Bar" [N n] | n > 2 -> f [N n]; _ -> h [s]))
  , with ["f$u : List $T0 -> $T1 .", "f$u [] = $1.", "f$u ($2a :: $2b) = $2."]
      (row "clauses-list" "function" b [A (list a), closed [] b, closed [a, list a] b] "f$u $0"
        (\[V (L vs), Do z, Do f] -> case vs of [] -> z []; v : rest -> f [v, L rest]))
  , row "twice" "function" a [fun [a] a, A a] "H.twice $0 $1" (\[Do f, V v] -> f [v] >>= f . pure)
  , row "compose" "function" c [fun [b] c, fun [a] b, A a] "H.compose $0 $1 $2" (\[Do f, Do g, V v] -> g [v] >>= f . pure)
  , row "again" "function" a [Num 0 4, fun [a] a, A a] "H.again $0 $1 $2" (\[K n, Do f, V v] -> times n (f . pure) v)
  , plain "partial-passed" "function" (list TInt) [A TInt, A (list TInt)] "L.map (H.scaled $0) $1" (\[N k, L vs] -> L [N (k * n + 1) | N n <- vs])
  , plain "partial-held" "function" (TPair TInt TInt) [A TInt, A TInt] "(part$u = H.scaled $0; (part$u $1, part$u 2))" (\[N k, N n] -> P (N (k * n + 1)) (N (2 * k + 1)))
  , plain "guarded-call" "function" TInt [A TInt] "r$u = $0; if r$u > 0 then H.share r$u else 0" (\[N n] -> N (if n > 0 then 1000 `div` n else 0))
  , risky (row "checked-call" "function" TInt [A TInt] "H.share (H.same $0)" (\[V (N n)] -> if n > 0 then pure (N (1000 `div` n)) else stop (Trap "need")))
  , with ["f$u : ($1a : Int | measure $1a) -> $T0 -> $T0 .", "f$u $1a $1b = if $1a <= 0 then $1b else f$u ($1a - 1) $1."]
      (row "counted-loop" "function" a [Num 0 5, closed [TInt, a] a, A a] "f$u $0 $2" (\[K n, Do f, V v] -> down n f v))
  , with ["f$u : (xs$u : List $T0 | measure xs$u) -> $T1 -> $T1 .", "f$u xs$u $1b = case xs$u of [] -> $1b | $1a :: rest$u -> f$u rest$u $1."]
      (row "list-loop" "function" b [A (list a), closed [a, b] b, A b] "f$u $0 $2" (\[V (L vs), Do f, V z] -> along (\v acc -> f [v, acc]) z vs))
  , with ["f$u : (xs$u : List $T0 | measure xs$u) -> List $T1 .", "f$u xs$u = case xs$u of [] -> [] | $1a :: rest$u -> $1 :: f$u rest$u."]
      (row "list-build" "function" (list b) [A (list a), closed [a] b] "f$u $0" (\[V (L vs), Do f] -> L <$> mapM (f . pure) vs))
  ]
  where
    times n f v = if n <= 0 then pure v else tick >> f v >>= times (n - 1) f
    down n f v = if n <= 0 then pure v else tick >> f [N n, v] >>= down (n - 1) f
    along _ acc [] = pure acc
    along f acc (v : rest) = tick >> f v acc >>= \acc' -> along f acc' rest

-- ---- whole numbers -----------------------------------------------------------

ints :: [Row]
ints =
  [ two "add" "$0 + $1" (+), two "subtract" "$0 - $1" (-), two "multiply" "$0 * $1" (*)
  , two "abs-min" "Mt.min (Mt.abs $0) $1" (min . abs), two "max" "Mt.max $0 $1" max
  , two "bit-and" "band $0 $1" (.&.), two "bit-or" "bor $0 $1" (.|.), two "bit-xor" "bxor $0 $1" xor
  , two "gcd" "Mt.gcd $0 $1" gcd
  , plain "divide" "int" TInt [A TInt, divisor] "$0 / $1" (\[N n, T d] -> N (n `div` signed d))
  , plain "modulo" "int" TInt [A TInt, divisor] "$0 % $1" (\[N n, T d] -> N (n `mod` signed d))
  , plain "quot-rem" "int" (TPair TInt TInt) [A TInt, divisor] "r$u = $0; (Mt.quot r$u $1, Mt.rem r$u $1)" (\[N n, T d] -> P (N (n `quot` signed d)) (N (n `rem` signed d)))
  , risky (row "divide-checked" "int" TInt [A TInt, A TInt] "$0 / H.same $1" (\[V (N n), V (N d)] -> if d == 0 then stop (Trap "zero") else pure (N (n `div` d))))
  , risky (row "modulo-checked" "int" TInt [A TInt, A TInt] "$0 % H.same $1" (\[V (N n), V (N d)] -> if d == 0 then stop (Trap "zero") else pure (N (n `mod` d))))
  , plain "divide-guarded" "int" TInt [A TInt, A TInt] "n$u = $0; d$u = $1; if d$u == 0 then 7 else n$u / d$u"
      (\[N n, N d] -> N (if d == 0 then 7 else n `div` d))
  , plain "clamp" "int" TInt [Num (-3) 0, Num 0 9, A TInt] "Mt.clamp $0 $1 $2" (\[N lo, N hi, N n] -> N (max lo (min hi n)))
  , plain "sign" "int" TInt [A TInt] "Mt.sign $0" (\[N n] -> N (signum n))
  -- `Mt.powInt` is `^`: a negative exponent is refused, which
  -- tests/conformance/std-math-powint-negative pins; it answered 0 here.
  , plain "power" "int" TInt [A TInt, Num 0 5] "Mt.powInt $0 $1" (\[N n, N k] -> N (n ^ k))
  , plain "raise" "int" TInt [A TInt, Num 0 5] "$0 ^ $1" (\[N n, N k] -> N (n ^ k))
  , plain "shift-left" "int" TInt [A TInt, Num 0 70] "BITSHIFTL $0 $1" (\[N n, N k] -> N (n `shiftL` fromInteger k))
  , plain "shift-right" "int" TInt [A TInt, Num 0 70] "BITSHIFTR $0 $1" (\[N n, N k] -> N (n `shiftR` fromInteger k))
  , plain "bit-set" "int" TInt [A TInt, Num 0 70] "BITSET $0 $1" (\[N n, N k] -> N (n .|. (1 `shiftL` fromInteger k)))
  , plain "bit-clear" "int" TInt [A TInt, Num 0 70] "BITCLEAR $0 $1" (\[N n, N k] -> N (n .&. complement (1 `shiftL` fromInteger k)))
  , plain "bit-test" "int" TBool [A TInt, Num 0 70] "BITTEST $0 $1" (\[N n, N k] -> B (n `shiftR` fromInteger k `mod` 2 == 1))
  , plain "bit-mask" "int" TInt [Num 0 70, Num 0 70] "BITMASK $0 $1" (\[N w, N o] -> N ((2 ^ w - 1) * 2 ^ o))
  , plain "even" "int" TBool [A TInt] "Mt.isEven $0" (\[N n] -> B (even n))
  , compared "<" (<), compared "<=" (<=), compared ">" (>), compared ">=" (>=)
  , row "hidden-equal" "int" TInt [A TInt] "r$u = $0; if r$u == H.same r$u then r$u - 1 else 0" (\[V (N n)] -> pure (N (n - 1)))
  ]
  where
    two n t f = plain n "int" TInt [A TInt, A TInt] t (\[N p, N q] -> N (f p q))
    compared o f = plain ("compare " ++ o) "int" TBool [A TInt, A TInt] ("$0 " ++ o ++ " $1") (\[N p, N q] -> B (f p q))
    divisor = Pick ["2", "(-2)", "7", "(-3)", "1", "4611686018427387904", "(-18446744073709551616)"]
    signed d = read (filter (`notElem` "()") d) :: Integer

-- ---- text --------------------------------------------------------------------

strings :: [Row]
strings =
  [ plain "text-add" "text" TText [A TText, A TText] "$0 + $1" (\[T s, T t] -> T (s ++ t))
  , plain "text-cat" "text" TText [A TText, A TText] "String.cat $0 $1" (\[T s, T t] -> T (s ++ t))
  , plain "text-length" "text" TInt [A TText] "S.length $0" (\[T s] -> size s)
  , plain "text-of" "text" TText [A a, A b] "\"<{$0}|{$1}>\"" (\[v, w] -> T ("<" ++ shown v ++ "|" ++ shown w ++ ">"))
  , plain "text-split" "text" (list TText) [seps, A TText] "S.split $0 $1" (\[T q, T s] -> texted (splitOn (unquote q) s))
  , plain "text-join" "text" TText [seps, A (list TText)] "S.join $0 $1" (\[T q, L ts] -> T (intercalate (unquote q) [t | T t <- ts]))
  , plain "text-lines" "text" (list TText) [A TText] "S.lines $0" (\[T s] -> texted (linesOf s))
  , plain "text-words" "text" (list TText) [A TText] "S.words $0" (\[T s] -> texted (wordsOf s))
  , plain "text-trim" "text" TText [A TText] "S.trim $0" (\[T s] -> T (trimEnd (dropWhile space s)))
  , plain "text-trim-left" "text" TText [A TText] "S.trimLeft $0" (\[T s] -> T (dropWhile space s))
  , plain "text-trim-right" "text" TText [A TText] "S.trimRight $0" (\[T s] -> T (trimEnd s))
  , plain "text-replace" "text" TText [seps, A TText, A TText] "S.replace $0 $1 $2" (\[T q, T new, T s] -> T (replaceIn (unquote q) new s))
  , plain "text-slice" "text" TText [A TInt, A TInt, A TText] "S.slice $0 $1 $2" (\[N p, N q, T s] -> T (sliceOf p q s))
  , plain "text-left" "text" TText [A TInt, A TText] "S.left $0 $1" (\[N n, T s] -> T (takeI n s))
  , plain "text-right" "text" TText [A TInt, A TText] "S.right $0 $1" (\[N n, T s] -> T (dropI (len s - max 0 n) s))
  , plain "text-drop-left" "text" TText [A TInt, A TText] "S.dropLeft $0 $1" (\[N n, T s] -> T (dropI n s))
  , plain "text-drop-right" "text" TText [A TInt, A TText] "S.dropRight $0 $1" (\[N n, T s] -> T (takeI (len s - max 0 n) s))
  , plain "text-starts" "text" TBool [A TText, A TText] "S.startsWith $0 $1" (\[T p, T s] -> B (p `isPrefixOf` s))
  , plain "text-ends" "text" TBool [A TText, A TText] "S.endsWith $0 $1" (\[T p, T s] -> B (p `isSuffixOf` s))
  , plain "text-contains" "text" TBool [A TText, A TText] "S.contains $0 $1" (\[T p, T s] -> B (find p s /= Nothing))
  , plain "text-index" "text" (opt TInt) [A TText, A TText] "S.indexOf $0 $1" (\[T p, T s] -> option (N <$> find p s))
  , plain "text-index-from" "text" (opt TInt) [A TInt, A TText, A TText] "S.indexFrom $0 $1 $2"
      (\[N k, T p, T s] -> option ((\at' -> N (at' + max 0 k)) <$> if max 0 k > len s then Nothing else find p (dropI k s)))
  , plain "text-count" "text" TInt [A TText, A TText] "S.count $0 $1" (\[T p, T s] -> N (if null p then 0 else len (splitOn p s) - 1))
  , plain "text-repeat" "text" TText [Num (-1) 4, A TText] "S.repeat $0 $1" (\[N n, T s] -> T (concat (replicate (fromInteger n) s)))
  , plain "text-pad-left" "text" TText [Num 0 8, Pick ["\"0\"", "\" \""], A TText] "S.padLeft $0 $1 $2" (\[N n, T q, T s] -> T (concat (replicate (fromInteger (n - len s)) (unquote q)) ++ s))
  , plain "text-pad-right" "text" TText [Num 0 8, Pick ["\".\"", "\" \""], A TText] "S.padRight $0 $1 $2" (\[N n, T q, T s] -> T (s ++ concat (replicate (fromInteger (n - len s)) (unquote q))))
  , plain "text-reverse" "text" TText [A TText] "S.reverse (S.reverse $0 + \"a\")" (\[T s] -> T ("a" ++ s))
  , plain "text-upper" "text" TText [A TText] "S.toUpper $0" (\[T s] -> T (map (ascii toUpper) s))
  , plain "text-lower" "text" TText [A TText] "S.toLower $0" (\[T s] -> T (map (ascii toLower) s))
  , plain "text-codes" "text" (list TInt) [A TText] "S.codes $0" (\[T s] -> L [N (toInteger (ord k)) | k <- s])
  , plain "text-from-codes" "text" TText [A (list TInt)] "S.fromCodes (L.map (fn k$u -> 97 + k$u % 26) $0)" (\[L ns] -> T [chr (97 + fromInteger (n `mod` 26)) | N n <- ns])
  , plain "text-from-int" "text" TText [A TInt] "S.fromInt $0" (\[N n] -> T (show n))
  , row "text-to-int" "text" a [A TText, arm [TInt] a, arm [] a] "case S.toInt $0 of Ok $1a -> $1 | Err _ -> $2"
      (\[V (T s), Do f, Do z] -> maybe (z []) (\n -> f [N n]) (whole s))
  , plain "text-order" "text" (list TText) [Pick ["Ord.string", "(Ord.reverse Ord.string)"], A (list TText)] "L.sortWith $0 $1"
      (\[T o, L ts] -> L (sortBy (if o == "Ord.string" then comparing asText else flip (comparing asText)) ts))
  , risky (row "text-at" "text" TInt [A TText, A TInt] "String.at $0 (H.same $1)"
      (\[V (T s), V (N k)] -> if k < 0 || k >= len s then stop (Trap "index") else pure (N (toInteger (ord (s !! fromInteger k))))))
  , row "text-map-codes" "text" TText [calmly [TInt] TInt, A TText] "S.mapCodes (fn k$u -> 97 + $0 k$u % 26) $1"
      (\[Do f, V (T s)] -> T <$> mapM (\k -> (\v -> chr (97 + fromInteger (number v `mod` 26))) <$> f [N (toInteger (ord k))]) s)
  ]
  where
    seps = Pick ["\",\"", "\"a\"", "\",,\"", "\" \"", "\"\""]
    unquote = filter (/= '"')
    size s = N (len s)
    texted = L . map T
    asText (T s) = s
    asText _ = ""
    space k = k == ' ' || (k >= '\t' && k <= '\r')
    trimEnd = reverse . dropWhile space . reverse
    ascii f k = if k < '\x80' then f k else k

whole :: String -> Maybe Integer
whole s = case s of
  '-' : ds | digits ds -> Just (negate (read ds))
  ds | digits ds -> Just (read ds)
  _ -> Nothing
  where digits ds = not (null ds) && all isDigit ds

len :: [x] -> Integer
len = toInteger . length

takeI, dropI :: Integer -> [x] -> [x]
takeI n = take (fromInteger (max 0 (min n 100000)))
dropI n = drop (fromInteger (max 0 (min n 100000)))

sliceOf :: Integer -> Integer -> [x] -> [x]
sliceOf p q s = dropI from (takeI (max from q) s) where from = max 0 p

find :: String -> String -> Maybe Integer
find p s = go 0 s
  where go n t | p `isPrefixOf` t = Just n
               | null t = Nothing
               | otherwise = go (n + 1) (drop 1 t)

splitOn :: String -> String -> [String]
splitOn "" s = [s]
splitOn p s = case find p s of
  Nothing -> [s]
  Just k -> takeI k s : splitOn p (dropI (k + len p) s)

replaceIn :: String -> String -> String -> String
replaceIn "" _ s = s
replaceIn old new s = intercalate new (splitOn old s)

linesOf :: String -> [String]
linesOf "" = []
linesOf s = let (l, rest) = break (== '\n') s in dropCr l : linesOf (drop 1 rest)
  where dropCr l = if "\r" `isSuffixOf` l then init l else l

wordsOf :: String -> [String]
wordsOf s = case dropWhile space s of
  "" -> []
  t -> let (w, rest) = break space t in w : wordsOf rest
  where space k = k == ' ' || (k >= '\t' && k <= '\r')

-- ---- lists -------------------------------------------------------------------

lists :: [Row]
lists =
  [ row "list-literal" "list" (list a) [arm [] a, arm [] a, arm [] a] "[$0, $1, $2]" (\ds -> L <$> sequence [d [] | Do d <- ds])
  , plain "list-cons" "list" (list a) [A a, A (list a)] "$0 :: $1" (\[v, L vs] -> L (v : vs))
  , row "list-map" "list" (list b) [either', fun [a] b, A (list a)] "$0.map $1 $2" (\[_, Do f, V (L vs)] -> L <$> mapM (f . pure) vs)
  , row "list-fold" "list" b [either', fun [b, a] b, A b, A (list a)] "$0.fold $1 $2 $3" (\[_, Do f, V z, V (L vs)] -> folding f z vs)
  , plain "list-take" "list" (list a) [either', A TInt, A (list a)] "$0.take $1 $2" (\[_, N n, L vs] -> L (takeI n vs))
  , plain "list-drop" "list" (list a) [either', A TInt, A (list a)] "$0.drop $1 $2" (\[_, N n, L vs] -> L (dropI n vs))
  , plain "list-len" "list" TInt [A (list a)] "List.len $0" (\[L vs] -> N (len vs))
  , plain "list-length" "list" TInt [A (list a)] "L.length $0" (\[L vs] -> N (len vs))
  , plain "list-add" "list" (list a) [A (list a), A (list a)] "$0 + $1" (\[L vs, L ws] -> L (vs ++ ws))
  , row "list-filter" "list" (list a) [fun [a] TBool, A (list a)] "L.filter $0 $1" (\[Do p, V (L vs)] -> L <$> keeping (holds . p . pure) vs)
  , row "list-foldr" "list" b [fun [a, b] b, A b, A (list a)] "L.foldr $0 $1 $2" (\[Do f, V z, V (L vs)] -> folding (\[acc, v] -> f [v, acc]) z (reverse vs))
  , row "list-indexed-map" "list" (list b) [fun [TInt, a] b, A (list a)] "L.indexedMap $0 $1" (\[Do f, V (L vs)] -> L <$> mapM (\(i, v) -> f [N i, v]) (zip [0 ..] vs))
  , plain "list-indexed" "list" (list (TPair TInt a)) [A (list a)] "L.indexed $0" (\[L vs] -> L [P (N i) v | (i, v) <- zip [0 ..] vs])
  , row "list-map-accum" "list" (TPair b (list c)) [fun [b, a] (TPair b c), A b, A (list a)] "L.mapAccum $0 $1 $2"
      (\[Do f, V z, V (L vs)] -> let go s [] = pure (s, [])
                                     go s (v : rest) = f [s, v] >>= \r -> case r of
                                       P s' w -> (\(end, ws) -> (end, w : ws)) <$> go s' rest
                                       _ -> error "mapAccum"
                                 in (\(s, ws) -> P s (L ws)) <$> go z vs)
  , row "list-filter-map" "list" (list b) [fun [a] (opt b), A (list a)] "L.filterMap $0 $1" (\[Do f, V (L vs)] -> (\ms -> L [v | C "Some" [v] <- ms]) <$> mapM (f . pure) vs)
  , row "list-concat-map" "list" (list b) [fun [a] (list b), A (list a)] "L.concatMap $0 $1" (\[Do f, V (L vs)] -> (\ls -> L (concat [ws | L ws <- ls])) <$> mapM (f . pure) vs)
  , plain "list-concat" "list" (list a) [A (list (list a))] "L.concat $0" (\[L ls] -> L (concat [vs | L vs <- ls]))
  , plain "list-reverse" "list" (list a) [A (list a)] "L.reverse $0" (\[L vs] -> L (reverse vs))
  , plain "list-append" "list" (list a) [A (list a), A (list a)] "L.append $0 $1" (\[L vs, L ws] -> L (vs ++ ws))
  , plain "list-sum" "list" TInt [A (list TInt)] "L.sum $0" (\[L vs] -> N (sum [n | N n <- vs]))
  , plain "list-product" "list" TInt [A (list TInt)] "L.product $0" (\[L vs] -> N (product [n | N n <- vs]))
  , row "list-any" "list" TBool [fun [a] TBool, A (list a)] "L.any $0 $1" (\[Do p, V (L vs)] -> B <$> anyOf (holds . p . pure) vs)
  , row "list-all" "list" TBool [fun [a] TBool, A (list a)] "L.all $0 $1" (\[Do p, V (L vs)] -> B . not <$> anyOf (fmap not . holds . p . pure) vs)
  , row "list-find" "list" (opt a) [fun [a] TBool, A (list a)] "L.find $0 $1"
      (\[Do p, V (L vs)] -> let go [] = pure none
                                go (v : rest) = holds (p [v]) >>= \ok -> if ok then pure (some v) else go rest
                            in go vs)
  , row "list-count" "list" TInt [fun [a] TBool, A (list a)] "L.count $0 $1" (\[Do p, V (L vs)] -> N . len <$> keeping (holds . p . pure) vs)
  , row "list-fold-while" "list" b [fun [b, a] (TPair TBool b), A b, A (list a)] "L.foldWhile (fn s$u v$u -> (r$u = $0 s$u v$u; (go$u, next$u) = r$u; if go$u then L.Continue next$u else L.Stop next$u)) $1 $2"
      (\[Do f, V z, V (L vs)] -> let go s [] = pure s
                                     go s (v : rest) = f [s, v] >>= \r -> case r of
                                       P on s' -> if truth on then go s' rest else pure s'
                                       _ -> error "foldWhile"
                                 in go z vs)
  , plain "list-min-max" "list" (TPair (opt TInt) (opt TInt)) [A (list TInt)] "r$u = $0; (L.minimum Ord.int r$u, L.maximum Ord.int r$u)"
      (\[L vs] -> if null vs then P none none else let ns = [n | N n <- vs] in P (some (N (minimum ns))) (some (N (maximum ns))))
  , row "list-smallest-by" "list" (opt a) [calmly [a] TInt, A (list a)] "L.minimum (Ord.by Ord.int $0) $1"
      (\[Do f, V (L vs)] -> best (<) <$> keyed f vs)
  , row "list-largest-by" "list" (opt a) [calmly [a] TInt, A (list a)] "L.maximum (Ord.by Ord.int $0) $1"
      (\[Do f, V (L vs)] -> best (>) <$> keyed f vs)
  , row "list-sort-by" "list" (list a) [Pick ["Ord.int", "(Ord.reverse Ord.int)"], calmly [a] TInt, A (list a)] "L.sortBy $0 $1 $2"
      (\[Word o, Do f, V (L vs)] -> (\ks -> L (map snd (sortBy (if o == "Ord.int" then comparing fst else flip (comparing fst)) ks))) <$> keyed f vs)
  , row "list-sort-two-keys" "list" (list a) [calmly [a] TInt, calmly [a] TText, A (list a)] "L.sortWith (Ord.thenBy (Ord.by Ord.int $0) (Ord.by Ord.string $1)) $2"
      (\[Do f, Do g, V (L vs)] -> do
          -- `thenBy` takes the tie's order first: `first |> Ord.thenBy tie`
          ks <- mapM (\v -> (\p q -> ((word q, number p), v)) <$> f [v] <*> g [v]) vs
          pure (L (map snd (sortBy (comparing fst) ks))))
  , plain "list-sort" "list" (list TInt) [A (list TInt)] "L.sortWith Ord.int $0" (\[L vs] -> L (sortBy (comparing number) vs))
  , plain "list-member" "list" TBool [A a, A (list a)] "L.member $0 $1" (\[v, L vs] -> B (v `elem` vs))
  , plain "list-unique" "list" (list a) [A (list a)] "L.unique $0" (\[L vs] -> L (foldl' (\seen v -> if v `elem` seen then seen else seen ++ [v]) [] vs))
  , plain "list-head" "list" (opt a) [A (list a)] "L.head $0" (\[L vs] -> option (firstOf vs))
  , plain "list-tail" "list" (opt (list a)) [A (list a)] "L.tail $0" (\[L vs] -> if null vs then none else some (L (drop 1 vs)))
  , plain "list-last" "list" (opt a) [A (list a)] "L.last $0" (\[L vs] -> option (firstOf (reverse vs)))
  , plain "list-get" "list" (opt a) [A TInt, A (list a)] "L.get $0 $1" (\[N i, L vs] -> option (at i vs))
  , plain "list-get-default" "list" a [A a, A TInt, A (list a)] "L.getWithDefault $0 $1 $2" (\[z, N i, L vs] -> maybe z id (at i vs))
  , risky (row "list-index" "list" a [A (list a), A TInt] "$0 ! H.same $1" (\[V (L vs), V (N i)] -> maybe (stop (Trap "index")) pure (at i vs)))
  , plain "list-set" "list" (list a) [A TInt, A a, A (list a)] "L.setAt $0 $1 $2" (\[N i, v, L vs] -> L [if j == i then v else w | (j, w) <- zip [0 ..] vs])
  , plain "list-remove" "list" (list a) [A TInt, A (list a)] "L.removeAt $0 $1" (\[N i, L vs] -> L [w | (j, w) <- zip [0 ..] vs, j /= i])
  , plain "list-split" "list" (TPair (list a) (list a)) [A TInt, A (list a)] "L.splitAt $0 $1" (\[N n, L vs] -> P (L (takeI n vs)) (L (dropI n vs)))
  , row "list-take-while" "list" (list a) [fun [a] TBool, A (list a)] "L.takeWhile $0 $1" (\[Do p, V (L vs)] -> L . fst <$> spanning (holds . p . pure) vs)
  , row "list-drop-while" "list" (list a) [fun [a] TBool, A (list a)] "L.dropWhile $0 $1" (\[Do p, V (L vs)] -> L . snd <$> spanning (holds . p . pure) vs)
  , row "list-partition" "list" (TPair (list a) (list a)) [fun [a] TBool, A (list a)] "L.partition $0 $1"
      (\[Do p, V (L vs)] -> (\ks -> P (L [v | (v, True) <- ks]) (L [v | (v, False) <- ks])) <$> mapM (\v -> (,) v <$> holds (p [v])) vs)
  , plain "list-zip" "list" (list (TPair a b)) [A (list a), A (list b)] "L.zip $0 $1" (\[L vs, L ws] -> L (zipWith P vs ws))
  , row "list-zip-with" "list" (list c) [fun [a, b] c, A (list a), A (list b)] "L.zipWith $0 $1 $2" (\[Do f, V (L vs), V (L ws)] -> L <$> mapM (\(v, w) -> f [v, w]) (zip vs ws))
  , plain "list-unzip" "list" (TPair (list a) (list b)) [A (list (TPair a b))] "L.unzip $0" (\[L ps] -> P (L [v | P v _ <- ps]) (L [w | P _ w <- ps]))
  , plain "list-intersperse" "list" (list a) [A a, A (list a)] "L.intersperse $0 $1" (\[v, L vs] -> L (drop 1 (concat [[v, w] | w <- vs])))
  , row "list-group-by" "list" (list (TPair b (list a))) [fun [a] b, A (list a)] "L.groupBy $0 $1"
      (\[Do f, V (L vs)] -> L . map (\(k, ws) -> P k (L ws)) . groups <$> mapM (\v -> (\k -> (k, v)) <$> f [v]) vs)
  , plain "list-repeat" "list" (list a) [Num (-1) 5, A a] "L.repeat $0 $1" (\[N n, v] -> L (replicate (fromInteger n) v))
  , plain "list-range" "list" (list TInt) [A TInt, Num (-2) 6] "r$u = $0; L.range r$u (r$u + $1)" (\[N n, N k] -> L (map N [n .. n + k]))
  , row "list-map-range" "list" (list a) [calmly [TInt] a, A TInt, Num (-2) 6] "r$u = $1; L.mapRange $0 r$u (r$u + $2)" (\[Do f, V (N n), K k] -> L <$> mapM (f . pure . N) [n .. n + k])
  , row "list-fold-range" "list" a [fun [a, TInt] a, A a, A TInt, Num (-2) 6] "z$u = $1; r$u = $2; L.foldRange $0 z$u r$u (r$u + $3)"
      (\[Do f, V z, V (N n), K k] -> folding f z (map N [n .. n + k]))
  , row "list-map-where" "list" (list a) [calmly [a] TBool, calmly [a] a, A (list a)] "L.mapWhere $0 $1 $2"
      (\[Do p, Do f, V (L vs)] -> L <$> mapM (\v -> holds (p [v]) >>= \ok -> if ok then f [v] else pure v) vs)
  , row "list-par-map" "list" (list b) [calmly [a] b, A (list a)] "L.parMap $0 $1" (\[Do f, V (L vs)] -> L <$> mapM (f . pure) vs)
  , plain "equal" "equality" TBool [A a, A a] "$0 == $1" (\[v, w] -> B (v == w))
  , plain "unequal" "equality" TBool [A a, A a] "$0 != $1" (\[v, w] -> B (v /= w))
  , plain "equal-self" "equality" TBool [A a] "r$u = $0; r$u == H.same r$u" (\[_] -> B True)
  ]
  where
    either' = Pick ["List", "L"]
    folding f z vs = case vs of { [] -> pure z; v : rest -> tick >> f [z, v] >>= \z' -> folding f z' rest }
    firstOf vs = case vs of { v : _ -> Just v; [] -> Nothing }

keeping :: (x -> Eval Bool) -> [x] -> Eval [x]
keeping p vs = (\ks -> [v | (v, True) <- ks]) <$> mapM (\v -> (,) v <$> p v) vs

anyOf :: (x -> Eval Bool) -> [x] -> Eval Bool
anyOf _ [] = pure False
anyOf p (v : rest) = p v >>= \ok -> if ok then pure True else anyOf p rest

spanning :: (x -> Eval Bool) -> [x] -> Eval ([x], [x])
spanning _ [] = pure ([], [])
spanning p vs@(v : rest) = p v >>= \ok -> if ok then (\(ws, us) -> (v : ws, us)) <$> spanning p rest else pure ([], vs)

keyed :: ([Value] -> Eval Value) -> [Value] -> Eval [(Integer, Value)]
keyed f = mapM (\v -> (\k -> (number k, v)) <$> f [v])

number :: Value -> Integer
number (N n) = n
number v = error ("not a number: " ++ show v)

word :: Value -> String
word (T s) = s
word v = error ("not a text: " ++ show v)

-- the first of the best keys
best :: (Integer -> Integer -> Bool) -> [(Integer, Value)] -> Value
best _ [] = none
best better (kv : rest) = some (snd (foldl' (\m n -> if fst n `better` fst m then n else m) kv rest))

at :: Integer -> [x] -> Maybe x
at i vs = if i < 0 || i >= len vs then Nothing else Just (vs !! fromInteger i)

groups :: Eq k => [(k, v)] -> [(k, [v])]
groups [] = []
groups ((k, v) : rest) = let (more, others) = span ((== k) . fst) rest in (k, v : map snd more) : groups others

-- ---- options, records, a sum type --------------------------------------------

options :: [Row]
options =
  [ plain "some" "option" (opt a) [A a] "Some $0" (\[v] -> some v)
  , row "option-map" "option" (opt b) [fun [a] b, A (opt a)] "O.map $0 $1" (\[Do f, V m] -> case m of C "Some" [v] -> some <$> f [v]; _ -> pure none)
  , row "option-then" "option" (opt b) [fun [a] (opt b), A (opt a)] "O.andThen $0 $1" (\[Do f, V m] -> case m of C "Some" [v] -> f [v]; _ -> pure none)
  , row "option-filter" "option" (opt a) [fun [a] TBool, A (opt a)] "O.filter $0 $1"
      (\[Do p, V m] -> case m of C "Some" [v] -> (\ok -> if ok then m else none) <$> holds (p [v]); _ -> pure none)
  , plain "option-default" "option" a [A a, A (opt a)] "O.withDefault $0 $1" (\[z, m] -> case m of C "Some" [v] -> v; _ -> z)
  , plain "option-or" "option" (opt a) [A (opt a), A (opt a)] "O.orElse $0 $1" (\[z, m] -> if m == none then z else m)
  , plain "option-to-list" "option" (list a) [A (opt a)] "O.toList $0" (\[m] -> case m of C "Some" [v] -> L [v]; _ -> L [])
  , plain "option-is-some" "option" TBool [A (opt a)] "O.isSome $0" (\[m] -> B (m /= none))
  , row "result-chain" "option" b [A TText, fun [TInt] TInt, arm [TInt] b, arm [] b]
      "case S.toInt $0 |> Rs.map $1 |> Rs.andThen (fn v$u -> (if v$u < 0 then Err \"low\" else Ok v$u)) of Ok $2a -> $2 | Err _ -> $3"
      (\[V (T s), Do f, Do g, Do z] -> case whole s of
          Nothing -> z []
          Just n -> number <$> f [N n] >>= \m -> if m < 0 then z [] else g [N m])
  , row "result-collect" "option" (opt (list TInt)) [A (list TText)] "O.fromResult (Rs.collect (L.map S.toInt $0))"
      (\[V (L ts)] -> pure (option (L . map N <$> mapM (whole . word) ts)))
  ]

records :: [Row]
records =
  [ plain "record" "record" TRow [A TInt, A TText] "(n$u = $0; s$u = $1; {count = n$u, name = s$u})" (\[N n, T s] -> R n s)
  , plain "record-count" "record" TInt [A TRow] "($0).count" (\[R n _] -> N n)
  , plain "record-name" "record" TText [A TRow] "(r$u = $0; r$u.name)" (\[R _ s] -> T s)
  , plain "record-update" "record" TRow [A TRow, A TInt] "(r$u = $0; {r$u | count = $1})" (\[R _ s, N n] -> R n s)
  , row "record-update-by" "record" TRow [A TRow, arm [TRow] TInt] "($1a = $0; {$1a | count = $1})"
      (\[V v@(R _ s), Do f] -> (\n -> R (number n) s) <$> f [v])
  , plain "shape-bar" "sum" TShape [A TInt] "H.Bar $0" (\[v] -> C "Bar" [v])
  , plain "shape-box" "sum" TShape [A TInt, A (list TInt)] "H.Box $0 $1" (\[v, w] -> C "Box" [v, w])
  , plain "shape-tag" "sum" TShape [A TText, A TBool] "H.Tag $0 $1" (\[v, w] -> C "Tag" [v, w])
  , plain "shape-area" "sum" TInt [A TShape] "H.area $0" (\[C k vs] -> N (case (k, vs) of
      ("Bar", [N n]) -> abs n
      ("Box", [N n, L ns]) -> n + sum [m | N m <- ns]
      ("Tag", [T s, B t]) -> if t then len s else 1
      _ -> 0))
  , plain "pair-first" "record" a [A (TPair a b)] "(p$u, _) = $0; p$u" (\[P v _] -> v)
  , plain "pair-second" "record" b [A (TPair a b)] "case $0 of (_, q$u) -> q$u" (\[P _ v] -> v)
  , plain "pair" "record" (TPair a b) [A a, A b] "($0, $1)" (\[v, w] -> P v w)
  ]

-- ---- maps --------------------------------------------------------------------

-- Hash maps have an order of their own, which nothing promises, so they are
-- looked at only through their entries by key and through folds that no order
-- changes. The hash is one of four, three of them crowded in different ways.
maps :: [Row]
maps =
  [ plain "map-from-list" "map" (hmap a) [hashes, A (list (TPair TInt a))] "Hm.fromList $0 Ord.int $1" (\[_, L ps] -> bound [(k, v) | P (N k) v <- ps])
  , plain "map-empty" "map" (hmap a) [hashes, A TInt, A a] "Hm.insert $1 $2 (Hm.empty $0 Ord.int)" (\[_, N k, v] -> M [(k, v)])
  ] ++ sharedMaps "map" "Hm" hmap ++
  [ plain "map-entries" "map" (list (TPair TInt a)) [A (hmap a)] "H.listed $0" (\[M kvs] -> L [P (N k) v | (k, v) <- kvs])
  , plain "map-fold" "map" TInt [A (hmap a)] "Hm.fold (fn s$u k$u _ -> s$u + 7 * k$u + 1) 0 $0" (\[M kvs] -> N (sum [7 * k + 1 | (k, _) <- kvs]))
  , plain "map-to-sorted" "map" (smap a) [A (hmap a)] "Hm.toSortedMap Ord.int $0" (\[m] -> m)
  , plain "map-snapshot" "map" (TPair (opt a) (opt a)) [A (hmap a), A TInt, A a] "(m$u = $0; k$u = $1; n$u = Hm.insert k$u $2 m$u; (Hm.get k$u m$u, Hm.get k$u n$u))"
      (\[M kvs, N k, v] -> P (option (lookup k kvs)) (some v))
  , plain "map-both-kept" "map" (TPair (list (TPair TInt a)) (list (TPair TInt a))) [A (hmap a), A TInt, A a, A TInt]
      "(m$u = $0; n$u = Hm.insert $1 $2 (Hm.remove $3 m$u); (H.listed m$u, H.listed n$u))"
      (\[M kvs, N k, v, N gone] -> P (entries kvs) (entries (Map.toAscList (Map.insert k v (Map.delete gone (Map.fromList kvs))))))
  , plain "map-changing" "linear" (list (TPair TInt TInt)) [A (list TInt)]
      "(ks$u = $0; m$u = L.fold (fn m$u k$u -> Hm.linInsertWith (fn p$u q$u -> p$u + q$u) (k$u % 5) 1 m$u) (Hm.linInts Unit) ks$u; (e$u, m$u) = Hm.linSortedList Ord.int m$u; _ = Hm.linFree m$u; e$u)"
      (\[L vs] -> L [P (N k) (N n) | (k, n) <- Map.toAscList (Map.fromListWith (+) [(n `mod` 5, 1) | N n <- vs])])
  ]
  where
    hashes = Pick ["H.plain", "H.low", "H.flat", "H.wide"]
    entries kvs = L [P (N k) v | (k, v) <- kvs]

bound :: [(Integer, Value)] -> Value
bound = M . Map.toAscList . Map.fromList

sorted :: [Row]
sorted =
  [ plain "sorted-from-list" "sorted" (smap a) [A (list (TPair TInt a))] "Sm.fromList Ord.int $0" (\[L ps] -> bound [(k, v) | P (N k) v <- ps])
  ] ++ sharedMaps "sorted" "Sm" smap ++
  [ plain "sorted-entries" "sorted" (list (TPair TInt a)) [A (smap a)] "Sm.entries $0" (\[M kvs] -> L [P (N k) v | (k, v) <- kvs])
  , plain "sorted-keys" "sorted" (list TInt) [A (smap a)] "Sm.keys $0" (\[M kvs] -> L [N k | (k, _) <- kvs])
  , plain "sorted-values" "sorted" (list a) [A (smap a)] "Sm.values $0" (\[M kvs] -> L (map snd kvs))
  , row "sorted-fold" "sorted" b [fun [b, TInt, a] b, A b, A (smap a)] "Sm.fold $0 $1 $2"
      (\[Do f, V z, V (M kvs)] -> let go s [] = pure s
                                      go s ((k, v) : rest) = f [s, N k, v] >>= \s' -> go s' rest
                                  in go z kvs)
  , plain "sorted-first" "sorted" (opt (TPair TInt a)) [A (smap a)] "Sm.first $0" (\[M kvs] -> case kvs of { (k, v) : _ -> some (P (N k) v); [] -> none })
  , plain "sorted-split" "sorted" (TPair (list TInt) (TPair (opt a) (list TInt))) [A TInt, A (smap a)]
      "((l$u, m$u, r$u) = Sm.split $0 $1; (Sm.keys l$u, (m$u, Sm.keys r$u)))"
      (\[N k, M kvs] -> P (L [N j | (j, _) <- kvs, j < k]) (P (option (lookup k kvs)) (L [N j | (j, _) <- kvs, j > k])))
  ]

sharedMaps :: String -> String -> (Ty -> Ty) -> [Row]
sharedMaps f m of' =
  [ plain (f ++ "-insert") f (of' a) [A TInt, A a, A (of' a)] (m ++ ".insert $0 $1 $2") (\[N k, v, M kvs] -> bound (kvs ++ [(k, v)]))
  , plain (f ++ "-remove") f (of' a) [A TInt, A (of' a)] (m ++ ".remove $0 $1") (\[N k, M kvs] -> M [kv | kv <- kvs, fst kv /= k])
  , plain (f ++ "-size") f TInt [A (of' a)] (m ++ ".size $0") (\[M kvs] -> N (len kvs))
  , plain (f ++ "-member") f TBool [A TInt, A (of' a)] (m ++ ".member $0 $1") (\[N k, M kvs] -> B (k `elem` map fst kvs))
  , plain (f ++ "-get") f (opt a) [A TInt, A (of' a)] (m ++ ".get $0 $1") (\[N k, M kvs] -> option (lookup k kvs))
  , plain (f ++ "-get-or") f a [A a, A TInt, A (of' a)] (m ++ ".getOr $0 $1 $2") (\[z, N k, M kvs] -> maybe z id (lookup k kvs))
  , row (f ++ "-alter") f (of' a) [A TInt, fun [opt a] (opt a), A (of' a)] (m ++ ".alter $0 $1 $2")
      (\[V (N k), Do g, V (M kvs)] -> (\r -> case r of
          C "Some" [v] -> bound (kvs ++ [(k, v)])
          _ -> M [kv | kv <- kvs, fst kv /= k]) <$> g [option (lookup k kvs)])
  , row (f ++ "-insert-with") f (of' a) [fun [a, a] a, A TInt, A a, A (of' a)] (m ++ ".insertWith $0 $1 $2 $3")
      (\[Do g, V (N k), V v, V (M kvs)] -> maybe (pure v) (\old -> g [old, v]) (lookup k kvs) >>= \w -> pure (bound (kvs ++ [(k, w)])))
  , row (f ++ "-map") f (of' b) [calmly [a] b, A (of' a)] (m ++ ".map $0 $1") (\[Do g, V (M kvs)] -> M <$> mapM (\(k, v) -> (,) k <$> g [v]) kvs)
  , row (f ++ "-filter") f (of' a) [calmly [TInt, a] TBool, A (of' a)] (m ++ ".filter $0 $1") (\[Do g, V (M kvs)] -> M <$> keeping (\(k, v) -> holds (g [N k, v])) kvs)
  , plain (f ++ "-union") f (of' a) [A (of' a), A (of' a)] (m ++ ".union $0 $1") (\[M p, M q] -> bound (q ++ p))
  , row (f ++ "-union-with") f (of' a) [calmly [a, a] a, A (of' a), A (of' a)] (m ++ ".unionWith $0 $1 $2")
      (\[Do g, V (M p), V (M q)] -> do
          both <- mapM (\(k, v) -> (,) k <$> maybe (pure v) (\w -> g [v, w]) (lookup k q)) p
          pure (bound (q ++ both)))
  , plain (f ++ "-equal") f TBool [A (of' a), A (of' a)] (m ++ ".equal $0 $1") (\[p, q] -> B (p == q))
  ]

-- ---- vectors -----------------------------------------------------------------

vectors :: [Row]
vectors =
  [ plain "vector-from-list" "vector" (vec a) [A (list a)] "Vector.fromList $0" (\[v] -> v)
  , plain "vector-to-list" "vector" (list a) [A (vec a)] "Vector.toList $0" (\[v] -> v)
  , plain "vector-len" "vector" TInt [A (vec a)] "Vector.len $0" (\[L vs] -> N (len vs))
  , plain "vector-push" "vector" (vec a) [A a, A (vec a)] "Vector.push $0 $1" (\[v, L vs] -> L (vs ++ [v]))
  , row "vector-map" "vector" (vec b) [fun [a] b, A (vec a)] "Vector.map $0 $1" (\[Do f, V (L vs)] -> L <$> mapM (f . pure) vs)
  , row "vector-filter" "vector" (vec a) [fun [a] TBool, A (vec a)] "Vector.filter $0 $1" (\[Do p, V (L vs)] -> L <$> keeping (holds . p . pure) vs)
  , row "vector-fold" "vector" b [fun [b, a] b, A b, A (vec a)] "Vector.fold $0 $1 $2"
      (\[Do f, V z, V (L vs)] -> let go s [] = pure s
                                     go s (v : rest) = f [s, v] >>= \s' -> go s' rest
                                 in go z vs)
  , risky (row "vector-get" "vector" a [A TInt, A (vec a)] "Vector.get (H.same $0) $1" (\[V (N i), V (L vs)] -> maybe (stop (Trap "index")) pure (at i vs)))
  , risky (row "vector-set" "vector" (vec a) [A TInt, A a, A (vec a)] "Vector.set (H.same $0) $1 $2"
      (\[V (N i), V v, V (L vs)] -> case at i vs of
          Nothing -> stop (Trap "index")
          Just _ -> pure (L [if j == i then v else w | (j, w) <- zip [0 ..] vs])))
  , plain "vector-get-guarded" "vector" (opt a) [A TInt, A (vec a)] "(i$u = $0; v$u = $1; if i$u >= 0 and i$u < Vector.len v$u then Some (Vector.get i$u v$u) else None)" (\[N i, L vs] -> option (at i vs))
  , plain "vector-kept" "vector" (TPair (list a) (list a)) [A (vec a), A a] "(v$u = $0; w$u = Vector.push $1 v$u; (Vector.toList v$u, Vector.toList w$u))" (\[L vs, v] -> P (L vs) (L (vs ++ [v])))
  ]

-- values that change in place: every step hands the one owner on
-- A linear vector's layout comes from its element's type, which must be known
-- where it is made: `typed` says it, since a list may be empty or never come.
-- Every part is worked out before the vector is made: one that exits while the
-- vector is there would drop it, which the compiler refuses.
linear :: [Row]
linear =
  [ plain "owned-sort" "linear" (TPair TInt (list TInt)) [A (list TInt)]
      "(h$u = V.sortWith Ord.int (Vector.Lin.fromList $0); (n$u, h$u) = Vector.Lin.len h$u; (n$u, Vector.Lin.toList h$u))" (\[L vs] -> P (N (len vs)) (L (sortBy (comparing number) vs)))
  , with (typed ++ ["made$u : List $T1 -> List $T1 .", "made$u v = v."]) $ row "owned-map" "linear" (list b) [fun [a] b, A (list a)] "made$u (Vector.Lin.toList (Vector.Lin.map $0 (Vector.Lin.fromList (typed$u $1))))" (\[Do f, V (L vs)] -> L <$> mapM (f . pure) vs)
  , with typed $ row "owned-fold" "linear" (TPair b (list a)) [fun [b, a] b, A b, A (list a)]
      "((r$u, h$u) = Vector.Lin.fold $0 $1 (Vector.Lin.fromList (typed$u $2)); (r$u, Vector.Lin.toList h$u))"
      (\[Do f, V z, V (L vs)] -> let go s [] = pure s
                                     go s (v : rest) = f [s, v] >>= \s' -> go s' rest
                                 in (\r -> P r (L vs)) <$> go z vs)
  , with typed $ row "owned-filter" "linear" (list a) [fun [a] TBool, A (list a)] "Vector.Lin.toList (Vector.Lin.filter $0 (Vector.Lin.fromList (typed$u $1)))" (\[Do p, V (L vs)] -> L <$> keeping (holds . p . pure) vs)
  , with typed $ plain "owned-push" "linear" (list a) [A (list a), A a] "(l$u = typed$u $0; v$u = $1; Vector.Lin.toList (Vector.Lin.push v$u (Vector.Lin.fromList l$u)))" (\[L vs, v] -> L (vs ++ [v]))
  , with typed $ risky (row "owned-swap" "linear" (list a) [A (list a), A TInt, A a]
      "(l$u = typed$u $0; i$u = H.same $1; v$u = $2; h$u = Vector.Lin.fromList l$u; (w$u, h$u) = Vector.Lin.get i$u h$u; h$u = Vector.Lin.set (H.same 0) w$u h$u; Vector.Lin.toList (Vector.Lin.push v$u h$u))"
      (\[V (L vs), V (N i), V v] -> maybe (stop (Trap "index")) (\w -> pure (L (w : drop 1 vs ++ [v]))) (at i vs)))
  , plain "owned-range-far" "linear" (list TInt) [A TInt, Num (-2) 5] "(r$u = $0; Vector.Lin.toList (Vector.Lin.range r$u (r$u + $1)))" (\[N n, N k] -> L (map N [n .. n + k]))
  , plain "owned-range" "linear" TInt [Num 0 5] "((s$u, h$u) = Vector.Lin.fold (fn s$u v$u -> 3 * s$u + v$u) 0 (Vector.Lin.range 1 $0); _ = Vector.Lin.free h$u; s$u)"
      (\[N n] -> N (foldl' (\s v -> 3 * s + v) 0 [1 .. n]))
  ]
  where typed = ["typed$u : List $T0 -> List $T0 .", "typed$u v = v."]

-- ---- floating point ----------------------------------------------------------

-- Every operation here is one IEEE defines to the last bit. A number is looked
-- at scaled and cut to a whole one, which every backend can print, and natively
-- also by its bits.
floats :: [Row]
floats =
  [ two "float-add" "$0 + $1" (+), two "float-subtract" "$0 - $1" (-), two "float-multiply" "$0 * $1" (*), two "float-divide" "$0 / $1" (/)
  , two "float-min" "Mt.minF $0 $1" (\p q -> if p < q then p else q), two "float-max" "Mt.maxF $0 $1" (\p q -> if p > q then p else q)
  , plain "float-of-int" "float" TF64 [A TInt] "F64.ofInt $0" (\[N n] -> D (fromRational (toRational n)))
  , plain "float-abs" "float" TF64 [A TF64] "Mt.absF $0" (\[D d] -> D (abs d))
  , plain "float-sqrt" "float" TF64 [A TF64] "Mt.sqrt $0" (\[D d] -> D (sqrt d))
  , plain "float-less" "float" TBool [A TF64, A TF64] "$0 < $1" (\[D p, D q] -> B (p < q))
  , plain "float-at-most" "float" TBool [A TF64, A TF64] "$0 <= $1" (\[D p, D q] -> B (p <= q))
  , plain "float-equal" "float" TBool [A TF64, A TF64] "$0 == $1" (\[D p, D q] -> B (p == q))
  , plain "float-scaled" "float" (opt TInt) [A TF64] "F64.toInt ($0 * 1048576.0)" (\[D d] -> cut truncate (d * 1048576))
  , plain "float-floor" "float" (opt TInt) [A TF64] "Mt.floor $0" (\[D d] -> cut floor d)
  , plain "float-ceiling" "float" (opt TInt) [A TF64] "Mt.ceiling $0" (\[D d] -> cut ceiling d)
  , plain "float-round" "float" (opt TInt) [A TF64] "Mt.round $0" (\[D d] -> cut (\e -> if e < 0 then negate (floor (0.5 - toRational e)) else floor (toRational e + 0.5)) d)
  , plain "float-truncate" "float" (opt TInt) [A TF64] "Mt.truncate $0" (\[D d] -> cut truncate d)
  -- one precision within the other: each step rounds once, to 24 bits
  , single "float32-add" "+" (+), single "float32-subtract" "-" (-), single "float32-multiply" "*" (*), single "float32-divide" "/" (/)
  , plain "float32-sqrt" "float" TF64 [A TF64] "F64.ofF32 (F32.sqrt (F32.ofF64 $0))" (\[D d] -> D (float2Double (sqrt (double2Float d))))
  , plain "float32-of-int" "float" TF64 [A TInt] "F64.ofF32 (F32.ofInt $0)" (\[N n] -> D (float2Double (fromRational (toRational n))))
  , plain "float32-to-int" "float" (opt TInt) [A TF64] "F32.toInt (F32.ofF64 $0)" (\[D d] -> cut truncate (float2Double (double2Float d)))
  , plain "float-greater" "float" TBool [A TF64, A TF64] "$0 > $1" (\[D p, D q] -> B (p > q))
  , plain "float-at-least" "float" TBool [A TF64, A TF64] "$0 >= $1" (\[D p, D q] -> B (p >= q))
  , plain "float-unequal" "float" TBool [A TF64, A TF64] "$0 != $1" (\[D p, D q] -> B (p /= q))
  , plain "float-finite" "float" TBool [A TF64] "Mt.isFinite $0" (\[D d] -> B (finite d))
  , plain "float-sum" "float" TF64 [A (list TInt)] "L.fold (fn s$u n$u -> s$u / 2.0 + F64.ofInt n$u) 0.0 $0" (\[L vs] -> D (foldl' (\s v -> s / 2 + fromRational (toRational (number v))) 0 vs))
  ]
  where
    two n t f = plain n "float" TF64 [A TF64, A TF64] t (\[D p, D q] -> D (f p q))
    single n o f = plain n "float" TF64 [A TF64, A TF64] ("F64.ofF32 (F32.ofF64 $0 " ++ o ++ " F32.ofF64 $1)") (\[D p, D q] -> D (float2Double (f (double2Float p) (double2Float q))))
    finite d = not (isNaN d || isInfinite d)
    cut :: (Double -> Integer) -> Double -> Value
    cut f d = if finite d then some (N (f d)) else none

-- ---- fixed widths ------------------------------------------------------------

widths :: [Row]
widths = concat [width 32 "I32" TI32, width 64 "I64" TI64] ++
  [ onlyNative (plain "i64-of-i32" "width" TI64 [A TI32] "I32.toI64 $0" (\[v] -> v))
  , onlyNative (plain "i64-of-i32-unsigned" "width" TI64 [A TI32] "I32.toI64U $0" (\[W n] -> W (n `mod` 2 ^ (32 :: Int))))
  , onlyNative (plain "i64-from-parts" "width" TI64 [A TInt, A TInt] "I64.fromParts $0 $1" (\[N hi, N lo] -> W (wrap 64 (hi * 2 ^ (32 :: Int) + lo `mod` 2 ^ (32 :: Int)))))
  , onlyNative (plain "i32-to-int-unsigned" "width" TInt [A TI32] "I32.toIntU $0" (\[W n] -> N (n `mod` 2 ^ (32 :: Int))))
  , onlyNative (plain "i64-of-halves" "width" TI64 [A TI32, A TI32] "I64.fromI32s $0 $1" (\[W hi, W lo] -> W (hi * 2 ^ (32 :: Int) + lo `mod` 2 ^ (32 :: Int))))
  , onlyNative (plain "i64-high-half" "width" TI32 [A TI64] "I64.hi32 $0" (\[W n] -> W (n `div` 2 ^ (32 :: Int))))
  , onlyNative (plain "i64-low-half" "width" TI32 [A TI64] "I64.lo32 $0" (\[W n] -> W (wrap 32 n)))
  -- a NaN's sign differs between machines
  , onlyNative (plain "i64-of-float-bits" "width" TI64 [A TF64] "r$u = $0; if r$u == r$u then I64.ofF64Bits r$u else I64.truncN 0"
      (\[D d] -> W (if isNaN d then 0 else wrap 64 (toInteger (castDoubleToWord64 d)))))
  , onlyNative (plain "float-of-bits" "width" TF64 [A TI64] "I64.toF64Bits $0" (\[W n] -> D (castWord64ToDouble (fromInteger n))))
  , onlyNative (plain "i64-high" "width" TInt [A TI64] "I64.hi $0" (\[W n] -> N (n `div` 2 ^ (32 :: Int) `mod` 2 ^ (32 :: Int))))
  , onlyNative (plain "i64-low" "width" TInt [A TI64] "I64.lo $0" (\[W n] -> N (n `mod` 2 ^ (32 :: Int))))
  , onlyNative (plain "i32-of-i64" "width" TI32 [A TI64] "I32.truncNI64 $0" (\[W n] -> W (wrap 32 n)))
  ]

width :: Int -> String -> Ty -> [Row]
width bits m t = map onlyNative
  [ op "add" "+" (+), op "subtract" "-" (-), op "multiply" "*" (*)
  , call "and" (.&.), call "or" (.|.), call "xor" xor
  , plain (tag "not") "width" t [A t] (m ++ ".not $0") (\[W n] -> W (complement n))
  , plain (tag "neg") "width" t [A t] (m ++ ".neg $0") (\[W n] -> W (wrap bits (negate n)))
  , shift "shl" (\n k -> n `shiftL` k), shift "shr" (\n k -> n `shiftR` k), shift "shrU" (\n k -> unsigned n `shiftR` k)
  , turn "rotl" id, turn "rotr" negate
  , shift "setBit" (\n k -> n .|. (1 `shiftL` k)), shift "clearBit" (\n k -> n .&. complement (1 `shiftL` k))
  , plain (tag "test-bit") "width" TBool [A t, Num 0 (toInteger bits - 1)] (m ++ ".testBit $0 $1") (\[W n, N k] -> B (n `shiftR` fromInteger k `mod` 2 == 1))
  , by "/" "divide" (\p q -> p `div` q), by "%" "modulo" (\p q -> p `mod` q)
  , named "quot" quot, named "rem" rem
  , named "divU" (\p q -> unsigned p `div` unsigned q), named "remU" (\p q -> unsigned p `mod` unsigned q)
  , test "<" (<), test "<=" (<=), test "==" (==)
  , unsignedly "ltU" (<), unsignedly "leU" (<=), unsignedly "gtU" (>), unsignedly "geU" (>=)
  , counted "clz" (\n -> toInteger (length (takeWhile not (reverse (digits n))))), counted "ctz" (\n -> toInteger (length (takeWhile not (digits n))))
  , counted "popcnt" (\n -> toInteger (popCount (unsigned n)))
  , plain (tag "of-int") "width" t [A TInt] (m ++ ".truncN $0") (\[N n] -> W (wrap bits n))
  , plain (tag "of-int-checked") "width" (opt TInt) [A TInt] ("O.map " ++ m ++ ".toInt (" ++ m ++ ".ofInt $0)") (\[N n] -> if wrap bits n == n then some (N n) else none)
  , plain (tag "to-int") "width" TInt [A t] (m ++ ".toInt $0") (\[W n] -> N n)
  , plain (tag "of-int-unsigned") "width" (opt TInt) [A TInt] ("O.map " ++ m ++ ".toInt (" ++ m ++ ".ofIntU $0)") (\[N n] -> if n >= 0 && n < 2 ^ bits then some (N (wrap bits n)) else none)
  , plain (tag "text") "width" TText [A t] (m ++ ".str $0") (\[W n] -> T (show n))
  , plain (tag "text-unsigned") "width" TText [A t] (m ++ ".strU $0") (\[W n] -> T (show (unsigned n)))
  , plain (tag "hex") "width" TText [A t] (m ++ ".hex $0") (\[W n] -> T (showHex (unsigned n) ""))
  , plain (tag "parse") "width" (opt TInt) [Pick (map show ([] ++ spelled))] ("case " ++ m ++ ".parse $0 of Ok r$u -> Some (" ++ m ++ ".toInt r$u) | Err _ -> None")
      (\[T w] -> maybe none (some . N . wrap bits) (spelling (2 ^ bits) (read w)))
  , plain (tag "parse-text") "width" (opt TInt) [A TText] ("case " ++ m ++ ".parse $0 of Ok r$u -> Some (" ++ m ++ ".toInt r$u) | Err _ -> None")
      (\[T w] -> maybe none (some . N . wrap bits) (spelling (2 ^ bits) w))
  , plain (tag "mask") "width" t [Pick ["0 0", "0 " ++ show bits, "1 0", "8 8", "3 " ++ show (bits - 3), show bits ++ " 0", "1 " ++ show (bits - 1)]] (m ++ ".mask $0")
      (\[T w] -> let [k, o] = map read (words w) in W (wrap bits ((2 ^ k - 1) * 2 ^ (o :: Int))))
  , plain (tag "to-float") "width" TF64 [A t] (m ++ ".toF64 $0") (\[W n] -> D (fromRational (toRational n)))
  , plain (tag "to-float-unsigned") "width" TF64 [A t] (m ++ ".toF64U $0") (\[W n] -> D (fromRational (toRational (unsigned n))))
  , plain (tag "of-float") "width" (opt TInt) [A TF64] ("O.map " ++ m ++ ".toInt (" ++ m ++ ".ofF64 $0)") (\[D d] -> cut (\n -> wrap bits n == n) d)
  , plain (tag "of-float-unsigned") "width" (opt TInt) [A TF64] ("O.map " ++ m ++ ".toInt (" ++ m ++ ".ofF64U $0)") (\[D d] -> cut (\n -> n >= 0 && n < 2 ^ bits) d)
  , plain (tag "fold") "width" t [A (list TInt)] ("L.fold (fn s$u n$u -> s$u * " ++ literal t (W 31) ++ " + " ++ m ++ ".truncN n$u) " ++ literal t (W 7) ++ " $0")
      (\[L vs] -> W (foldl' (\s v -> wrap bits (s * 31 + number v)) 7 vs))
  ]
  where
    tag n = (if bits == 32 then "i32-" else "i64-") ++ n
    unsigned n = n `mod` 2 ^ bits
    digits n = [unsigned n `shiftR` k `mod` 2 == 1 | k <- [0 .. bits - 1]]
    op n o f = plain (tag n) "width" t [A t, A t] ("$0 " ++ o ++ " $1") (\[W p, W q] -> W (wrap bits (f p q)))
    unsignedly n f = plain (tag n) "width" TBool [A t, A t] (m ++ "." ++ n ++ " $0 $1") (\[W p, W q] -> B (f (unsigned p) (unsigned q)))
    cut fits d
      | isNaN d || isInfinite d = none
      | otherwise = let n = truncate d in if fits n then some (N (wrap bits n)) else none
    call n f = plain (tag n) "width" t [A t, A t] (m ++ "." ++ n ++ " $0 $1") (\[W p, W q] -> W (wrap bits (f p q)))
    shift n f = plain (tag n) "width" t [A t, Num 0 (toInteger bits - 1)] (m ++ "." ++ n ++ " $0 $1") (\[W p, N k] -> W (wrap bits (f p (fromInteger k))))
    -- a rotation goes round: any Int is a count
    turn n way = plain (tag n) "width" t [A t, A TInt] (m ++ "." ++ n ++ " $0 $1")
      (\[W p, N c] -> let k = fromInteger (way c `mod` toInteger bits) in W (wrap bits ((unsigned p `shiftL` k) .|. (unsigned p `shiftR` (bits - k)))))
    divisors = Pick (map show ([1, 2, 3, 7, 10, 65536] :: [Integer]) ++ ["(-1)", "(-2)", "(-7)"])
    divisor w = read (filter (`notElem` "()") w) :: Integer
    by o n f = plain (tag n) "width" t [A t, divisors] ("$0 " ++ o ++ " " ++ m ++ ".truncN $1") (\[W p, T q] -> W (wrap bits (f p (divisor q))))
    named n f = plain (tag n) "width" t [A t, divisors] (m ++ "." ++ n ++ " $0 (" ++ m ++ ".truncN $1)") (\[W p, T q] -> W (wrap bits (f p (divisor q))))
    test o f = plain (tag ("compare " ++ o)) "width" TBool [A t, A t] ("$0 " ++ o ++ " $1") (\[W p, W q] -> B (f p q))
    counted n f = plain (tag n) "width" TInt [A t] (m ++ "." ++ n ++ " $0") (\[W p] -> N (f p))

-- a fixed width's text: a sign, then digits or `0x` and hexadecimal ones, for a
-- magnitude that the width's bits can hold
spelling :: Integer -> String -> Maybe Integer
spelling limit w = signed <$> magnitude
  where
    (sign, rest) = span (`elem` "+-") w
    signed n = if sign == "-" then negate n else n
    magnitude = case rest of
      _ | length sign > 1 -> Nothing
      '0' : 'x' : ds -> number 16 ds
      ds -> number 10 ds
    number base ds
      | null ds || not (all (`elem` take base "0123456789abcdef") (map toLower ds)) = Nothing
      | n >= limit = Nothing
      | otherwise = Just n
      where n = foldl' (\k d -> k * toInteger base + toInteger (digitToInt d)) 0 ds

spelled :: [String]
spelled = ["0", "-1", "+7", "0x10", "-0xFf", "2147483647", "2147483648", "-2147483649", "4294967295", "4294967296", "0xffffffff",
           "9223372036854775808", "-9223372036854775808", "18446744073709551615", "18446744073709551616", "-", "0x", "+-1", " 1", "1 ", "12a"]

-- ---- codecs ------------------------------------------------------------------

codecs :: [Row]
codecs = concat
  [ [ plain (way ++ "-" ++ n) "codec" t [A t] ("case H." ++ way ++ " (H." ++ con ++ " $0) of H." ++ con ++ " r$u -> r$u | _ -> error \"trap:1000;\"") (\[v] -> v)
    | way <- ["wired", "quickly", "jsoned"] ]
  | (n, con, t) <- [("int", "Whole", TInt), ("ints", "Ints", list TInt), ("texts", "Texts", list TText), ("pairs", "Pairs", list (TPair TInt TText)), ("shapes", "Shapes", list TShape), ("rows", "Rows", list TRow)] ]

-- ---- effects and actors ------------------------------------------------------

-- `Ask` is always answered, so it may be performed in a callback, and its arm may
-- not exit further out. `Quit` may leave its handler and `Pass` the one around
-- it, which no function value may do.
effectful :: [Row]
effectful =
  [ row "handle" "effect" a [Code Local [TInt] TInt, Under Ask a] "handle Ask.ask $0a -> $0 in { $1 }" (\[Do h, Held body] -> body (h . pure))
  , row "handle-pass" "effect" a [arm [TInt] TInt, Under Pass a] "handle Pass.pass $0a -> $0 in { $1 }" (\[Do h, Held body] -> body (h . pure))
  , row "handle-exit" "effect" a [arm [TInt] TBool, Also 0 a, Also 0 TInt, Under Quit a]
      "handle Quit.quit $0a -> (if $0 then exit $1 else $2) in { $3 }"
      (\[Do leaves, Do end, Do go, Held body] -> do
          me <- newHandler
          r <- caught (body (\v -> holds (leaves [v]) >>= \out' -> if out' then end [v] >>= stop . Leave me else go [v]))
          case r of
            Left (Leave who v) | who == me -> pure v
            Left why -> stop why
            Right v -> pure v)
  ]

actors :: [Row]
actors =
  [ risky (plain "mail" "actor" a [A a] "H.mail $0" (\[v] -> v))
  , risky $ row "aside" "actor" b [only [] a, arm [a] b, arm [] b] "case T.aside (T.current Unit) $0 of Ok $1a -> $1 | Err _ -> $2"
      (\[Do f, Do g, Do z] -> caught (f []) >>= \r -> case r of
          Right v -> g [v]
          Left (Trap _) -> z []
          Left why -> stop why)
  ]
