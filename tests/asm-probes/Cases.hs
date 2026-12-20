module Cases where

import Data.List (nub, sortOn)
import Data.Word (Word64)

data Family = Classic | Composed deriving (Eq, Show)

-- Every node produces an Int from the same two free Int variables. Internal
-- binders never escape, so replacing a node by either child is type-safe.
data Op = Add | Sub | Mul | Branch | Unpack | Fields | Capture | Match
  deriving (Eq, Show)
data Expr = X | Y | Lit Int | Bin Op Expr Expr deriving (Eq, Show)

render :: Expr -> String
render X = "x"
render Y = "y"
render (Lit n) = show n
render (Bin op l r) = "(" ++ body ++ ")"
  where
    a = render l
    b = render r
    body = case op of
      Add -> a ++ " + " ++ b
      Sub -> a ++ " - " ++ b
      Mul -> a ++ " * " ++ b
      Branch -> "if x < y then " ++ a ++ " else " ++ b
      Unpack -> "(left,right) = (" ++ a ++ ", " ++ b ++ "); left - right"
      Fields -> "row = {lo = " ++ a ++ ", hi = " ++ b ++ "}; row.hi - row.lo"
      Capture -> "offset = " ++ b ++ "; (fn arg -> arg + offset) " ++ a
      Match -> "case (if x == y then None else Some " ++ a ++ ") of Some item -> item | None -> " ++ b

-- FP-RISC Int arithmetic is exact, including promotion out of tagged words.
eval :: Integer -> Integer -> Expr -> Integer
eval x _ X = x
eval _ y Y = y
eval _ _ (Lit n) = fromIntegral n
eval x y (Bin op l r) = case op of
  Add -> a + b
  Sub -> a - b
  Mul -> a * b
  Branch -> if x < y then a else b
  Unpack -> a - b
  Fields -> b - a
  Capture -> a + b
  Match -> if x == y then b else a
  where a = eval x y l
        b = eval x y r

operations :: Expr -> [Op]
operations (Bin op l r) = op : operations l ++ operations r
operations _ = []

-- Greedy, strictly decreasing rewrites, including simplification inside a subtree.
smaller :: Expr -> [Expr]
smaller e = sortOn size $ nub $ filter ((< size e) . size) (steps e)
  where
    size = length . render
    steps (Bin op a b) = [X,Y,a,b] ++ [Bin op t b | t <- smaller a]
                                  ++ [Bin op a t | t <- smaller b]
    steps (Lit n) | n > 1 = [Lit 1]
    steps _ = []

next :: Word64 -> Word64
next w = w * 6364136223846793005 + 1442695040888963407

pick :: Word64 -> Int -> Int
pick w n = fromIntegral (w `div` 4294967296) `mod` n

-- Split a fixed operation budget, independently of the chosen constructors.
-- Rotate the root to keep all five non-arithmetic forms in short runs.
compositeOps :: [Op]
compositeOps = [Branch, Unpack, Fields, Capture, Match]

generate :: Family -> Int -> Expr
generate Composed seed = node (compositeOps !! (seed `mod` length compositeOps)) (4 + pick start 6) start
  where
    start = next (fromIntegral seed)
    choices = compositeOps ++ [Add,Sub,Mul]
    tree 0 w = [X,Y,X,Y,Lit 1,Lit 3] !! pick w 6
    tree n w = node (choices !! pick w (length choices)) n (next w)
    node op n w = Bin op (tree left (next w)) (tree (n-1-left) (next (w+13)))
      where left = pick (next (next w)) n
generate Classic seed = classic seed

-- Keep two interesting examples from the original pilot corpus.
classic :: Int -> Expr
classic 16 = Bin Sub (Bin Sub (plus Y) (Bin Sub X X)) (Bin Add (plus X) (Bin Mul X (Lit 16)))
  where plus t = Bin Add t t
classic 6 = Bin Add (Bin Mul (Bin Mul Y (Lit 2)) (Lit 16)) (Bin Mul (Bin Sub Y Y) (Lit 8))
classic seed = tree (1 + pick start 3) (next start)
  where
    start = next (fromIntegral seed)
    tree :: Int -> Word64 -> Expr
    tree 0 w = [X,Y] !! pick w 2
    tree d w = case pick w 3 of
      2 -> Bin Mul a (Lit ([2,3,4,8,16] !! pick (next w) 5))
      i -> Bin ([Add,Sub] !! i) a (tree (d-1) (next (next w + 13)))
      where a = tree (d-1) (next w)

rules :: [String]
rules = ["add-zero","mul-one","self-sub","double","same-arms","unused","repeat",
         "literal","sub-zero","let-copy","recursion","loop","tuple","record","match","higher-order"]

rule :: Int -> String
rule 16 = "repeat"
rule seed = rules !! (seed `mod` length rules)

-- Each template supplies a separate arithmetic oracle and two equivalent bodies.
program :: Family -> Int -> Expr -> (String,String)
program family seed e = (unlines [helpers,fn "base" base,fn "probe" probe,mainLine], expected)
  where
    a = render e
    k = show (2 + seed `mod` 17)
    (helpers,base,probe,oracle) = case rule seed of
      "add-zero" -> simple (a ++ " + 0")
      "mul-one" -> simple (a ++ " * 1")
      "self-sub" -> ("","0",a ++ " - " ++ a,const 0)
      "double" -> ("",a ++ " + " ++ a,a ++ " * 2",(*2))
      "same-arms" -> simple ("if x < y then " ++ a ++ " else " ++ a)
      "unused" -> simple ("unused = x * " ++ k ++ "; " ++ a)
      "repeat" -> ("","t = " ++ a ++ "; t + t",a ++ " + " ++ a,(*2))
      "literal" -> ("",a ++ " + 21",a ++ " + (7 * 3)",(+21))
      "sub-zero" -> simple (a ++ " - 0")
      "let-copy" -> simple ("t = " ++ a ++ "; u = t; u")
      "recursion" -> ("total : (n : Int | measure n) -> Int .\ntotal n = if n <= 0 then 0 else n + total (n - 1).",
                      a ++ " + 10",a ++ " + total 4",(+10))
      "loop" -> ("walk : (n : Int | measure n) -> Int -> Int .\nwalk n t = if n <= 0 then t else walk (n - 1) (t + 1).",
                 a ++ " + 5","walk 5 " ++ a,(+5))
      "tuple" -> simple ("(u,v) = (" ++ a ++ ", y); u")
      "record" -> simple ("r = {value = " ++ a ++ ", other = y}; r.value")
      "match" -> simple ("case Some " ++ a ++ " of Some u -> u | None -> 0")
      "higher-order" -> ("apply f z = f z.",a ++ " + 1","apply (fn z -> z + 1) " ++ a,(+1))
      _ -> error "unknown rule"
    simple body = ("",a,body,id)
    fn name body = name ++ " : Int -> Int -> Int .\n" ++ name ++ " x y = " ++ body ++ "."
    samples = [(0,0),(-3,7),(7,-3),(6,6),(fromIntegral (seed `mod` 101 - 50),fromIntegral (seed `mod` 79 - 39))]
              ++ case family of
                   Classic -> []
                   Composed -> [(limit,2),(0-limit,limit),(limit,limit)]
    limit = 4611686018427387903
    arg n | n < 0 = "(0 - " ++ show (-n) ++ ")"
          | otherwise = show n
    calls = ["{" ++ name ++ " " ++ arg x ++ " " ++ arg y ++ "}" | (x,y) <- samples, name <- ["base","probe"]]
    output = "\"" ++ unwords calls ++ "\""
    mainLine = "main = print " ++ (if family == Composed && odd seed then "(" ++ output ++ ")" else output) ++ "."
    expected = unwords [show (oracle (eval x y e)) | (x,y) <- samples, _ <- [1,2::Int]]
