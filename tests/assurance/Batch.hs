-- Intent: many cases in one program. A case is one generated term, printed for
-- each input on a line of its own, so a wrong line names its case and a refused
-- definition its case by where it stands. The number of a case is all that its
-- program depends on.
module Batch where

import Control.Exception (ErrorCall (..), SomeException, mapException)
import Data.List (intercalate, nub)
import Data.Word (Word64)
import Forms
import Terms

-- `constant`: the input is written into the call, where the compiler sees it
data Case = Case { ident :: Int, constant :: Bool, body :: Expr } deriving (Eq, Show)

inputs :: [Integer]
inputs = [-3, 0, 1, 5, 4611686018427387903]

-- Cases of forms both hosts have are numbered from 0, those rooted in a form
-- that only native has from here.
nativeFrom :: Int
nativeFrom = 10000000

shared, native1 :: [Row]
shared = [r | r <- rows, runs r == Everywhere]
native1 = [r | r <- rows, runs r == NativeOnly]

onlyOnNative :: Case -> Bool
onlyOnNative = any ((== NativeOnly) . runs) . rowsOf . body

top :: Bool -> Place
top nat = Place { scope = [("x", TInt)], effects = [], calm = False, native = nat }

-- The root form rotates with the number, so a full turn has each one at least
-- once at the top, and there it matters: a term that would print the same if its
-- root form meant something else is made again. So is one whose answer would be
-- too large to print, or too long in the making.
caseFor :: Int -> (Case, Int)
caseFor n = blaming n (go 0)
  where
    nat = n >= nativeFrom
    known = if nat then native1 else shared
    root = known !! (n `mod` length known)
    go tries
      | tries > 200 = error ("no usable term for " ++ show root)
      | answered e && tells root e = (Case n (even (n `div` 2)) e, tries)
      | otherwise = go (tries + 1)
      where e = fst (runGen (rooted nat root) (seed n tries))

seed :: Int -> Int -> Word64
seed n tries = fromIntegral (n * 1000 + tries) * 0x9E3779B97F4A7C15

-- does it show in the answers what this form means?
tells :: Row -> Expr -> Bool
tells r e = [outcome x e | x <- inputs] /= [outcome x (reform (\t q -> if name q == name r then askew t q else q) e) | x <- inputs]

-- the form with another meaning: other values, and another reason to stop
askew :: Ty -> Row -> Row
askew t r = r { meaning = \got -> caught (meaning r got) >>= \end -> case end of
  Right v -> pure (skewed t v)
  Left (Trap _) -> stop (Trap "another")
  Left other -> stop other }

-- another value of the same type, for as many values as there are
skewed :: Ty -> Value -> Value
skewed t v = case v of
  N n -> N (n + 1)
  B b -> B (not b)
  T s -> T (s ++ "!")
  W n -> W (if n == 0 then 1 else negate n)
  D d -> D (if d == 0 || isNaN d || isInfinite d then 1 else negate d)
  L [] -> L []
  L (w : ws) -> L (skewed (part 0) w : ws)
  P a b -> P (skewed (part 0) a) b
  R n s -> R (n + 1) s
  C "Some" _ -> none
  C "None" [] -> C "Some" (take 1 (reverse (simplest (part 0))))
  C "Dot" [] -> C "Bar" [N 1]
  C _ _ -> C "Dot" []
  M [] -> M []
  M ((k, w) : rest) -> M ((k, skewed (part 0) w) : rest)
  where part i = case t of { TList a -> a; TVec a -> a; TOpt a -> a; TPair a b -> [a, b] !! i; TMap a -> a; TSorted a -> a; _ -> TInt }

answered :: Expr -> Bool
answered e = not (any big [outcome x e | x <- inputs])
  where big r = case r of Left (Big _) -> True; _ -> False

-- a printable term with this form at its top
rooted :: Bool -> Row -> Gen Expr
rooted nat r = do
  size <- (4 +) <$> below 9
  e <- form (if nat then rows else shared) (top nat) r [] size
  case viewer (typeOf e) of
    Nothing -> pure e
    Just v -> do
      uid <- below 1000000
      pure (App v uid (maybe [] id (match (slotOf v) (typeOf e) [])) [E e])
  where slotOf v = case ins v of { A t : _ -> t; _ -> error "a viewer takes one value" }

-- a mistake of this suite's own, with the case that met it
blaming :: Int -> a -> a
blaming n = mapException (\e -> ErrorCall ("case " ++ show n ++ " cannot be worked out, which is this suite's own mistake: " ++ concat (take 1 (lines (show (e :: SomeException))))))

line :: Case -> Integer -> String
line c x = blaming (ident c) $ (\l -> length l `seq` l) $ show (ident c) ++ " " ++ show x ++ " " ++ case outcome x (body c) of
  Right v -> "= " ++ concatMap (\k -> if k == '\n' then "\\n" else [k]) (shown v)
  Left (Trap why) -> "trap " ++ why
  Left why -> error ("it has no answer: " ++ show why)

expected :: [Case] -> [String]
expected = map snd . inOrder

-- the lines as a program prints them, each with its case
inOrder :: [Case] -> [(Int, String)]
inOrder cs = [(ident c, line c x) | x <- inputs, c <- cs, not (constant c)] ++ [(ident c, line c x) | c <- cs, constant c, x <- inputs]

-- the program's lines, each with the case it belongs to
source :: [Case] -> [(Maybe Int, String)]
source cs = map ((,) Nothing) before ++ own ++ map ((,) Nothing) after
  where
    own = [(Just (ident c), l) | c <- cs, l <- written c]
    before = [ "profile base, effects.", "H = use \"tests/assurance/kit\"." ]
      ++ [n ++ " = use \"std/" ++ m ++ "\"." | (n, m) <- modules, any (mentioned (n ++ ".") . snd) own]
      ++ [ "effect Ask { ask : Int -> Int }.", "effect Pass { pass : Int -> Int }.", "effect Quit { quit : Int -> Int }." ]
    after =
      [ "main ="
      , "  _ = H.runs [" ++ commas ["(" ++ show (ident c) ++ ", " ++ named c ++ ")" | c <- cs, not (constant c)] ++ "] [" ++ commas (map number inputs) ++ "];"
      , "  _ = H.fixed [" ++ commas ["(" ++ show (ident c) ++ ", " ++ number x ++ ", fn u -> " ++ named c ++ " " ++ number x ++ ")" | c <- cs, constant c, x <- inputs] ++ "];"
      , "  0." ]
    modules = [("L", "list"), ("S", "string"), ("O", "option"), ("Rs", "result"), ("Hm", "map"), ("Sm", "sortedmap"), ("V", "vector"), ("Mt", "math"), ("Ord", "order"), ("W", "wire"), ("J", "json"), ("T", "typedactor")]
    named c = "c" ++ show (ident c)
    written c = let (t, ds) = render (body c) in filter (not . null) (concatMap lines ds) ++ [named c ++ " : Int -> String .", named c ++ " x = \"{" ++ t ++ "}\"."]
    number x = if x < 0 then "(" ++ show x ++ ")" else show x
    commas = intercalate ", "

mentioned :: String -> String -> Bool
mentioned word s = go ' ' s
  where go _ [] = False
        go before t@(k : rest) = (take (length word) t == word && before `notElem` (['a' .. 'z'] ++ ['A' .. 'Z'] ++ ['0' .. '9'] ++ ".")) || go k rest

covered :: [Case] -> [String]
covered = nub . concatMap (features . body)
