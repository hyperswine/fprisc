module Assembly where

import Data.List (isPrefixOf, isInfixOf, stripPrefix, tails)
import Data.Maybe (mapMaybe)
import Text.Read (readMaybe)

type Stats = [(String,Int)]

body :: String -> String -> [String]
body name asm = takeWhile (not . isPrefixOf ("# native-insns-v1: " ++ name ++ " ")) $
                dropWhile (not . isPrefixOf ("# fn " ++ name ++ " ")) (lines asm)

-- Only count adjacent operations. Never look through labels or intervening code.
suspects :: [String] -> Stats
suspects ls = [(name,length (filter test windows)) | (name,test) <- checks]
  where
    windows = [(words a,words b) | (a:b:_) <- tails (ls ++ [""])]
    clean = takeWhile (/= ',')
    move [op,a,b] | op `elem` ["mov","movq","mv"] && not ('(' `elem` (a++b)) = Just (clean a,b)
    move _ = Nothing
    stack s = any (`isInfixOf` s) ["[sp,","[x29,","(%rsp)","(%rbp)","(sp)","(s0)"]
    memory (op:reg:addr) | op `elem` ["ldr","ldur","ld","str","stur","sd"] && stack (unwords addr) =
      Just ("l" `isPrefixOf` op,clean reg,unwords addr)
    memory ["movq",s,d] | stack s = Just (True,d,clean s)
                        | stack d = Just (False,clean s,d)
    memory _ = Nothing
    pair load store (a,b) = case (memory a,memory b) of
      (Just (x,r,p),Just (y,s,q)) -> x == load && y == store && p == q && (r == s || not (x || y))
      _ -> False
    next ([op,to],[label]) = op `elem` ["b","jmp","j"] && label == to ++ ":"
    next _ = False
    checks = [("self-move",maybe False (uncurry (==)) . move . fst),
              ("copy-back",\(a,b) -> case (move a,move b) of
                  (Just (s,d),Just (t,u)) -> s == u && d == t
                  _ -> False),
              ("duplicate-load",pair True True),("overwritten-store",pair False False),
              ("store-reload",pair False True),("branch-next",next)]

measure :: String -> String -> Either String Stats
measure name asm = case body name asm of
  header:ls | "typed-ir " `isInfixOf` header && not (null ops)
             && any (isPrefixOf ("# native-insns-v1: " ++ name ++ " ")) (lines asm) -> do
    meta <- mapM (field header) ["frame","spills","reloads","stores"]
    pure $ [("insns",length ops),("calls",length (filter (`elem` ["bl","call","callq","jal"]) ops))]
           ++ meta ++ suspects ls
    where ops = [op | line <- ls, "    " `isPrefixOf` line, op:_ <- [words line], take 1 op `notElem` [".","#"]]
  _ -> Left ("missing typed function " ++ name)
  where
    field header k = case mapMaybe (stripPrefix (k++"=") >=> readMaybe) (words header) of
      [v] -> Right (k,v)
      _ -> Left ("missing metric " ++ k)
    (>=>) f g x = f x >>= g

changes :: Stats -> Stats -> Stats
changes a b = [(k,v-u) | (k,v) <- b, Just u <- [lookup k a]]

warnings :: Stats -> [String]
warnings diff = [k | (k,v) <- diff, v >= if k == "insns" then 4 else 1]
