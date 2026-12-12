-- Wcet.Json: a JSON reader for the two files `fpr wcet` reads: a target's
-- timing manifest and the compiler's path facts. Strict where a lenient
-- reader would change a number: a key written twice, trailing text, an
-- unescaped control character and a malformed number are errors. Numbers are
-- exact rationals.
module Wcet.Json
  ( Json (..), parse, Reader, field, optional, fields, text, integer, natural, rational, bool, list, orNull ) where

import Data.Char (chr, digitToInt, isDigit, isHexDigit)
import Data.List (intercalate)
import Data.Ratio (denominator, numerator, (%))

data Json = Null | Bool Bool | Number Rational | String String | Array [Json] | Object [(String, Json)]
  deriving (Eq, Show)

type Reader a = Either String a

parse :: String -> Reader Json
parse src = case value (space src) of
  Right (v, rest) | null (space rest) -> Right v
                  | otherwise -> Left ("text after the JSON value: " ++ near rest)
  Left e -> Left e

value :: String -> Reader (Json, String)
value s = case s of
  '{' : r -> object (space r)
  '[' : r -> array (space r)
  '"' : r -> do (t, rest) <- string r; Right (String t, rest)
  _ | Just r <- word "null" -> Right (Null, r)
    | Just r <- word "true" -> Right (Bool True, r)
    | Just r <- word "false" -> Right (Bool False, r)
  c : _ | c == '-' || isDigit c -> number s
  _ -> Left ("expected a JSON value at " ++ near s)
  where
    word w = if take (length w) s == w then Just (drop (length w) s) else Nothing

object, array :: String -> Reader (Json, String)
object ('}' : r) = Right (Object [], r)
object s = go [] s
  where
    go seen r0 = case r0 of
      '"' : r -> do
        (k, r1) <- string r
        if k `elem` map fst seen then Left ("the key " ++ show k ++ " is written twice") else Right ()
        r2 <- expect ':' (space r1)
        (v, r3) <- value (space r2)
        let here = (k, v) : seen
        case space r3 of
          ',' : r4 -> go here (space r4)
          '}' : r4 -> Right (Object (reverse here), r4)
          r4 -> Left ("expected , or } at " ++ near r4)
      _ -> Left ("expected a key at " ++ near r0)
array (']' : r) = Right (Array [], r)
array s = go [] s
  where
    go seen r0 = do
      (v, r1) <- value r0
      case space r1 of
        ',' : r2 -> go (v : seen) (space r2)
        ']' : r2 -> Right (Array (reverse (v : seen)), r2)
        r2 -> Left ("expected , or ] at " ++ near r2)

string :: String -> Reader (String, String)
string = go []
  where
    go acc s = case s of
      '"' : r -> Right (reverse acc, r)
      '\\' : 'u' : r -> do
        (n, r1) <- hex r
        if n >= 0xD800 && n < 0xDC00
          then case r1 of
            '\\' : 'u' : r2 -> do
              (m, r3) <- hex r2
              if m >= 0xDC00 && m < 0xE000 then go (chr (0x10000 + (n - 0xD800) * 0x400 + (m - 0xDC00)) : acc) r3 else Left "an unpaired surrogate in a string"
            _ -> Left "an unpaired surrogate in a string"
          else if n >= 0xDC00 && n < 0xE000 then Left "an unpaired surrogate in a string" else go (chr n : acc) r1
      '\\' : c : r | Just d <- lookup c [('"', '"'), ('\\', '\\'), ('/', '/'), ('b', '\b'), ('f', '\f'), ('n', '\n'), ('r', '\r'), ('t', '\t')] -> go (d : acc) r
      '\\' : _ -> Left "an unknown escape in a string"
      c : r | c < ' ' -> Left "a control character in a string"
            | otherwise -> go (c : acc) r
      [] -> Left "a string is not closed"
    hex r = let (h, rest) = splitAt 4 r in
      if length h == 4 && all isHexDigit h then Right (foldl (\a d -> a * 16 + digitToInt d) 0 h, rest) else Left "a malformed \\u escape"

number :: String -> Reader (Json, String)
number s0 = do
  let (sign, s1) = case s0 of '-' : r -> (-1, r); _ -> (1, s0)
      (whole, s2) = span isDigit s1
  if null whole || (length whole > 1 && take 1 whole == "0") then Left ("a malformed number at " ++ near s0) else Right ()
  (frac, s3) <- case s2 of
    '.' : r | (d@(_ : _), r') <- span isDigit r -> Right (d, r')
            | otherwise -> Left ("a malformed number at " ++ near s0)
    _ -> Right ("", s2)
  (ex, s4) <- case s3 of
    e : r | e `elem` "eE" ->
      let (neg, r1) = case r of '-' : q -> (True, q); '+' : q -> (False, q); _ -> (False, r)
      in case span isDigit r1 of
           (d@(_ : _), r2) | length d <= 4 -> Right (if neg then negate (read d) else read d :: Integer, r2)
           _ -> Left ("a malformed number at " ++ near s0)
    _ -> Right (0, s3)
  let mantissa = fromInteger (read (whole ++ frac)) / 10 ^ length frac :: Rational
  Right (Number (sign * mantissa * (if ex < 0 then 1 % (10 ^ negate ex) else fromInteger (10 ^ ex))), s4)

space :: String -> String
space = dropWhile (`elem` " \t\r\n")

expect :: Char -> String -> Reader String
expect c s = case s of
  x : r | x == c -> Right r
  _ -> Left ("expected " ++ [c] ++ " at " ++ near s)

near :: String -> String
near s = if null s then "the end" else show (take 24 s)

-- ---- reading what was parsed ----------------------------------------------

-- `fields names v`: v is an object with exactly these keys
fields :: [String] -> Json -> Reader (String -> Json)
fields names v = case v of
  Object kvs
    | extra@(_ : _) <- [k | (k, _) <- kvs, k `notElem` names] -> Left ("unknown key " ++ commas extra)
    | missing@(_ : _) <- [k | k <- names, k `notElem` map fst kvs] -> Left ("missing key " ++ commas missing)
    | otherwise -> Right (\k -> maybe Null id (lookup k kvs))
  _ -> Left "expected an object"
  where commas = intercalate ", " . map show

field :: String -> Json -> Reader Json
field k v = optional k v >>= maybe (Left ("missing key " ++ show k)) Right

optional :: String -> Json -> Reader (Maybe Json)
optional k v = case v of Object kvs -> Right (lookup k kvs); _ -> Left "expected an object"

text :: Json -> Reader String
text v = case v of String s -> Right s; _ -> Left "expected a string"

rational :: Json -> Reader Rational
rational v = case v of Number n -> Right n; _ -> Left "expected a number"

integer, natural :: Json -> Reader Integer
integer v = rational v >>= \n -> if denominator n == 1 then Right (numerator n) else Left "expected an integer"
natural v = integer v >>= \n -> if n >= 0 then Right n else Left "expected a number that is not negative"

bool :: Json -> Reader Bool
bool v = case v of Bool b -> Right b; _ -> Left "expected true or false"

list :: (Json -> Reader a) -> Json -> Reader [a]
list f v = case v of Array xs -> mapM f xs; _ -> Left "expected a list"

orNull :: (Json -> Reader a) -> Json -> Reader (Maybe a)
orNull f v = case v of Null -> Right Nothing; _ -> Just <$> f v
