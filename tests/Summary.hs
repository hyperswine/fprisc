-- Codegen.Summary (pipeline Step 7): a carried summary always holds the
-- facts of the function it holds. Every simplification pass's result is
-- carried, as the driver carries it, and compared with a fresh analysis.
module Main where
import Codegen.IR
import Codegen.Policy
import Codegen.ControlFlow
import Codegen.Lower (lowerProgram)
import Codegen.Simplify
import Codegen.Summary
import Core.Syntax
import Control.Monad (foldM, unless)
import qualified Data.Map.Strict as M

check :: String -> Bool -> IO ()
check label ok = unless ok (error ("summary: " ++ label))

app :: String -> [Core] -> Core
app n = foldl CApp (CVar n)
v :: String -> Core
v = CVar

prog :: Prog
prog = M.fromList
  [("loop",(["i","limit","a","b","divisor"],
     CIf (app ">=" [v "i",v "limit"]) (v "a")
       (CLet "q" (app "/" [v "a",v "divisor"])
         (CIf (app "<" [v "i",CInt 2])
           (app "loop" [app "+" [v "i",CInt 1],v "limit",v "b",v "a",v "divisor"])
           (app "loop" [app "+" [v "i",CInt 1],v "limit",v "b",v "a",v "divisor"]))))),
   ("sum",(["n","a"],CIf (app "==" [v "n",CInt 0]) (v "a")
     (app "sum" [app "-" [v "n",CInt 1],app "+" [v "a",v "n"]]))),
   ("pick",(["n"],CIf (app "<" [v "n",CInt 2]) (CInt 1) (CIf (app ">" [v "n",CInt 9]) (v "n") (CInt 7)))),
   ("fib",(["n"],CIf (app "<" [v "n",CInt 2]) (v "n")
     (app "+" [app "fib" [app "-" [v "n",CInt 1]],app "fib" [app "-" [v "n",CInt 2]]])))]

fresh :: Summary -> Bool
fresh s = let f = summaryFn s; flow = analyze f
              operands = [v | block <- fnBlocks f, v <- concatMap (\(Instr _ op) -> opUses op) (bInstrs block) ++ termUses (bTerm block)]
              counts = M.fromListWith (+) [(v, 1 :: Int) | v <- operands]
          in all (\(v,n) -> useCount s v == n) (M.toList counts) && summaryFlow s == flow && summaryLoops s == naturalLoops f flow

main :: IO ()
main = do
  totals <- fmap concat $ mapM run
    [m2Policy, m2Policy {polEarlyLoops = True}, m2Policy {polProfile = Rv32},
     m2Policy {polProfile = Builtin, polFuel = False, polStackCheck = StackStatic}]
  let keptCount = length (filter id totals)
  -- passes do change the shape of these functions: the facts are dropped then
  check "some edit dropped its facts" (keptCount < length totals)
  -- the shape is what decides: the same blocks with another entry are not the same function
  let f = fst (lowerProgram m2Policy M.empty prog prog M.empty M.empty) M.! "pick"
      s = summarize f
      other = f {fnEntry = bId (last (fnBlocks f))}
      emptied = f {fnBlocks = [b {bInstrs = []} | b <- fnBlocks f]}
  check "the same function keeps the facts" (kept s f)
  check "an edit of instructions alone keeps them, and they are its facts" (kept s emptied && fresh (carry s emptied) && emptied /= f)
  check "removed operands disappear from the counts" (all (\v -> useCount (carry s emptied) v == useCount (summarize emptied) v)
    [v | b <- fnBlocks f, Instr _ op <- bInstrs b, v <- opUses op])
  check "another entry drops them" (not (kept s other) && fresh (carry s other))
  check "a pure function has no cycle" (not (summaryCyclic s))
  putStrLn ("Summary: carried facts equal fresh facts after every pass (" ++ show keptCount ++ " of " ++ show (length totals) ++ " edits kept them)")
  where
    run policy = do
      let (ir, failures) = lowerProgram policy M.empty prog prog M.empty M.empty
      check ("lowering: " ++ show failures) (null failures)
      fmap concat $ mapM (\f -> snd <$> foldM step (summarize f, []) (passesWith (policyOptions policy))) (M.elems ir)
    step (s, acc) (name, pass) = do
      let f' = pass s
          s' = carry s f'
      check (name ++ " on " ++ fnName f' ++ ": the carried facts are the function's") (fresh s')
      check (name ++ ": a cycle is a cycle") (summaryCyclic s' == summaryCyclic (summarize f'))
      pure (s', if f' == summaryFn s then acc else kept s f' : acc)
