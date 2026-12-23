-- Intent: construct well-typed terminating programs without consulting the
-- compiler. Only x is free and all subtrees return Int. This lets the reducer
-- replace a parent by either child without capturing a local binder.
module Programs where

import Data.List (intercalate, nub, sortOn)
import Data.Word (Word64)

data Op = Plus | Minus | Times | Choose | Pair | Fields | Capture | Optional
        | Fold | MapFold | VectorFold | Utf8 | Countdown | Take | Match | ShortCircuit
  deriving (Eq, Show, Enum, Bounded)
data Expr = X | Lit Integer | Node Op Expr Expr | Trace Int Expr deriving (Eq, Show)
data Variant = Valid | BadCondition | UnknownName | LostOwner | CopiedOwner deriving (Eq, Show)

ops :: [Op]
ops = [minBound .. maxBound]

-- Rotate the root to cover every form in 16 consecutive seeds. Split the
-- remaining operation budget between children to bound even skewed trees.
generate :: Int -> Expr
generate seed = Trace seed $ branch (ops !! mod seed (length ops)) (4 + pick w 5) (next w)
  where
    w = next (fromIntegral seed)
    next :: Word64 -> Word64
    next v = v * 6364136223846793005 + 1442695040888963407
    pick :: Word64 -> Int -> Int
    pick v n = fromIntegral (mod (div v 4294967296) (fromIntegral n))
    tree 0 v = [X,X,Lit 0,Lit 1,Lit 7,Lit 4611686018427387904] !! pick v 6
    tree n v = branch (ops !! pick v (length ops)) n (next v)
    branch op n v = Node op (tree k (next v)) (tree (n-1-k) (next (next v)))
      where k = pick v n

features :: Expr -> [Op]
features (Trace _ e) = features e
features (Node op a b) = nub (op : features a ++ features b)
features _ = []

-- Use mathematical identities for the ordered folds. A swapped callback
-- order must not pass just because two backends share an implementation.
eval :: Integer -> Expr -> Integer
-- Every seed compares a fused callback pipeline with its ordered mathematical
-- fold. Every fourth seed also checks both snapshots of a collision trace.
eval x (Trace seed e) = foldl (\s v -> s*3+v+x) 0 [eval x e,x,toInteger (seed `mod` 29)]
eval x X = x
eval _ (Lit n) = n
eval x (Node op l r) = case op of
  Plus -> a + b
  Minus -> a - b
  Times -> a * b
  Choose -> if a < b then x else 0
  Pair -> b - a
  Fields -> a + 2*b
  Capture -> a*x + b
  Optional -> if x == 0 then b else a + 1
  Fold -> 100*a + 10*x + b
  MapFold -> a + b + 2*x
  VectorFold -> x - a - b
  Utf8 -> if x < 0 then a + 5 else b + 4
  Countdown -> a + b + 10
  Take -> if x == 0 then 0 else a + b
  Match -> if x < 0 then a else b
  ShortCircuit -> if a < b && x /= 0 then 1 else 0
  where a = eval x l
        b = eval x r

render :: Expr -> String
render (Trace seed e) = "(owned = Marked (" ++ render e ++ "); "
  ++ "n = unpackMark owned; ys = [" ++ "n,x," ++ show (seed `mod` 29) ++ "]; "
  ++ "total = List.fold (fn acc y -> 3 * acc + y) 0 (List.map (fn z -> z + x) ys); "
  ++ (if withMap seed then "verifyMap x total" else "total") ++ ")"
render X = "x"
render (Lit n) = show n
render (Node op l r) = "(" ++ body ++ ")"
  where
    a = render l
    b = render r
    xs = "[" ++ a ++ ", " ++ b ++ "]"
    body = case op of
      Plus -> a ++ " + " ++ b
      Minus -> a ++ " - " ++ b
      Times -> a ++ " * " ++ b
      Choose -> "if " ++ a ++ " < " ++ b ++ " then x else 0"
      Pair -> "(lo,hi) = (" ++ a ++ ", " ++ b ++ "); hi - lo"
      Fields -> "row = {lo = " ++ a ++ ", hi = " ++ b ++ "}; row.lo + 2 * row.hi"
      Capture -> "bias = " ++ b ++ "; (fn y -> y * x + bias) " ++ a
      Optional -> "case (if x == 0 then None else Some " ++ a ++ ") of Some y -> y + 1 | None -> " ++ b
      Fold -> "List.fold (fn acc y -> acc * 10 + y) 0 [" ++ a ++ ", x, " ++ b ++ "]"
      MapFold -> "List.fold (fn acc y -> acc + y) 0 (List.map (fn z -> z + x) " ++ xs ++ ")"
      VectorFold -> "Vector.fold (fn acc y -> acc - y) x (Vector.fromList " ++ xs ++ ")"
      Utf8 -> "if x < 0 then " ++ a ++ " + String.len \"π水\" else " ++ b ++ " + String.len \"🌱\""
      Countdown -> "steps 4 (" ++ a ++ " + " ++ b ++ ")"
      Take -> "List.fold (fn acc y -> acc + y) 0 (List.take (if x == 0 then 0 else 2) " ++ xs ++ ")"
      Match -> "case (if x < 0 then [" ++ a ++ "] else []) of h :: _ -> h | [] -> " ++ b
      ShortCircuit -> "if (" ++ a ++ " < " ++ b ++ ") and (x != 0) then 1 else 0"

-- Mix signed high words with a common low word. The expected bindings are
-- computed here, independently of trie traversal and of insertion order.
withMap :: Int -> Bool
withMap seed = seed `mod` 4 == 0

-- A reduced ownership counterexample still needs its linear type even
-- after the shrinker has removed the entire callback trace.
ownerHelpers :: [String]
ownerHelpers =
  ["Marked 1 = Type (Marked Int).","unpackMark : Marked -> Int.","unpackMark tok = Marked n = tok; n."]

helpers :: Expr -> [String]
helpers (Trace seed _) = ownerHelpers ++
  if not (withMap seed) then [] else
    [ "M = use \"std/map\".", "O = use \"std/order\"."
    , "wide k = (k - 6) * 18446744073709551616 + " ++ show salt ++ "."
    , "verifyMap x value ="
    , "  before = M.fromList wide O.int [" ++ intercalate "," (map entry before) ++ "];"
    , "  after = M.insert " ++ show updated ++ " (x + 97) (M.remove " ++ show removed ++ " before);"
    , "  if " ++ check "after" after ++ " and " ++ check "before" before
       ++ " then value else error \"map persistence\"." ]
  where
    salt = seed `mod` 619
    keys = take (6 + salt `mod` 5) $ map (\i -> (salt + 7*i) `mod` 13) [0..]
    before = zip keys [1..]
    removed = keys !! (salt `mod` length keys)
    updated = keys !! ((salt + 1) `mod` length keys)
    after = (updated,97) : filter (\(k,_) -> k /= removed && k /= updated) before
    entry (k,v) = "(" ++ show k ++ ",x + " ++ show (v :: Int) ++ ")"
    check name pairs = intercalate " and " $
      ("M.size " ++ name ++ " == " ++ show (length pairs)) :
      [ "M.getOr 999 " ++ show k ++ " " ++ name ++ " == " ++ maybe "999" (\v -> "x + " ++ show v) (lookup k pairs) | k <- keys ]
helpers _ = []

mutation :: Int -> Variant
mutation seed = [BadCondition,UnknownName,LostOwner,CopiedOwner] !! ((seed + seed `div` 4) `mod` 4)

-- Mutate only the result context so reduction preserves the intended error.
program :: Variant -> Expr -> (String, String)
program variant expr = (unlines (support ++ helper ++ definition), expected)
  where
    support = case expr of
      Trace{} -> helpers expr
      _ | variant `elem` [LostOwner,CopiedOwner] -> ownerHelpers
        | otherwise -> []
    helper = if Countdown `elem` features expr then
      ["steps : (n : Int | measure n) -> Int -> Int.",
       "steps n acc = if n <= 0 then acc else steps (n - 1) (acc + n)."] else []
    definition = ["sample : Int -> Int.", "sample x = " ++ body ++ ".",
                  "main = print \"{sample (0 - 3)} {sample 0} {sample 1} {sample 5}\"."]
    src = render expr
    (body, expected) = case variant of
      Valid -> (src, unwords [show (eval x expr) | x <- [-3,0,1,5]] ++ "\n")
      LostOwner -> ("t = Marked (" ++ src ++ "); 1", "linear variable 't' used 0 time(s)")
      CopiedOwner -> ("t = Marked (" ++ src ++ "); unpackMark t + unpackMark t", "linear variable 't' used 2 time(s)")
      BadCondition -> ("if " ++ src ++ " then 0 else 1", "Type mismatch in case scrutinee")
      UnknownName -> (src ++ " + missingValue", "I can't find 'missingValue' in scope")

smaller :: Expr -> [Expr]
smaller e = sortOn size $ nub $ filter ((< size e) . size) (steps e)
  where
    -- Break ties between single-character constants and x. A byte count
    -- alone leaves arbitrary digits in an otherwise minimal expression.
    size t = (length (render t), weight t)
    weight (Trace _ a) = weight a + 1
    weight X = 0
    weight (Lit n) = n + 1
    weight (Node _ a b) = weight a + weight b
    steps (Trace seed a) = a : [Trace seed t | t <- steps a]
    steps (Node op a b) = [X,Lit 0,Lit 1,a,b] ++ [Node op t b | t <- steps a]
                                             ++ [Node op a t | t <- steps b]
    steps (Lit _) = [X,Lit 0,Lit 1]
    steps _ = []
