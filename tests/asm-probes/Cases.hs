module Cases where

import Data.List (nub, sortOn)
import Data.Word (Word64)

data Expr = X | Y | Lit Int | Bin Char Expr Expr deriving (Eq, Show)

render :: Expr -> String
render X = "x"
render Y = "y"
render (Lit n) = show n
render (Bin op l r) = "(" ++ render l ++ " " ++ [op] ++ " " ++ render r ++ ")"

eval :: Int -> Int -> Expr -> Int
eval x _ X = x
eval _ y Y = y
eval _ _ (Lit n) = n
eval x y (Bin op l r) = f (eval x y l) (eval x y r)
  where f = case op of '+' -> (+); '-' -> (-); _ -> (*)

-- Greedy, strictly decreasing rewrites, including simplification inside a subtree.
smaller :: Expr -> [Expr]
smaller e = sortOn size $ nub $ filter ((< size e) . size) (steps e)
  where
    size = length . render
    steps (Bin op a b) = [X,Y,a,b] ++ [Bin op t b | t <- smaller a]
                                  ++ [Bin op a t | t <- smaller b]
    steps (Lit n) | n > 1 = [Lit 1]
    steps _ = []

-- Keep two interesting examples from the original pilot corpus.
generate :: Int -> Expr
generate 16 = Bin '-' (Bin '-' (plus Y) (Bin '-' X X)) (Bin '+' (plus X) (Bin '*' X (Lit 16)))
  where plus t = Bin '+' t t
generate 6 = Bin '+' (Bin '*' (Bin '*' Y (Lit 2)) (Lit 16)) (Bin '*' (Bin '-' Y Y) (Lit 8))
generate seed = tree (1 + pick start 3) (next start)
  where
    start = next (fromIntegral seed)
    next :: Word64 -> Word64
    next w = w * 6364136223846793005 + 1442695040888963407
    pick w n = fromIntegral (w `div` 4294967296) `mod` n
    tree :: Int -> Word64 -> Expr
    tree 0 w = [X,Y] !! pick w 2
    tree d w = case pick w 3 of
      2 -> Bin '*' a (Lit ([2,3,4,8,16] !! pick (next w) 5))
      i -> Bin ("+-" !! i) a (tree (d-1) (next (next w + 13)))
      where a = tree (d-1) (next w)

rules :: [String]
rules = ["add-zero","mul-one","self-sub","double","same-arms","unused","repeat",
         "literal","sub-zero","let-copy","recursion","loop","tuple","record","match","higher-order"]

rule :: Int -> String
rule 16 = "repeat"
rule seed = rules !! (seed `mod` length rules)

-- Each template supplies a separate arithmetic oracle and two equivalent bodies.
program :: Int -> Expr -> (String,String)
program seed e = (unlines [helpers,fn "base" base,fn "probe" probe,mainLine], expected)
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
    samples = [(0,0),(-3,7),(7,-3),(6,6),(seed `mod` 101 - 50,seed `mod` 79 - 39)]
    arg n | n < 0 = "(0 - " ++ show (-n) ++ ")"
          | otherwise = show n
    calls = ["{" ++ name ++ " " ++ arg x ++ " " ++ arg y ++ "}" | (x,y) <- samples, name <- ["base","probe"]]
    mainLine = "main = print \"" ++ unwords calls ++ "\"."
    expected = unwords [show (oracle (eval x y e)) | (x,y) <- samples, _ <- [1,2::Int]]
