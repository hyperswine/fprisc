-- Codegen.Summary (pipeline Step 7): a carried summary always holds the
-- facts of the function it holds. Every simplification pass's result is
-- carried, as the driver carries it, and compared with a fresh analysis.
module Main where
import Codegen.IR
import Codegen.Policy
import Codegen.ControlFlow
import Codegen.Expression (lowerProgram)
import Codegen.Simplify
import Codegen.Summary
import Codegen.Verify (verifySummariesWidth, checkSummaries, recheckSummaries)
import Core.Syntax
import Control.Monad (foldM, unless, forM_)
import Data.Bits (testBit)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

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
              defs = [(v,op) | b <- fnBlocks f, Instr (Just (v,_)) op <- bInstrs b]
          in summaryBlocks s == M.fromList [(bId b,b) | b <- fnBlocks f]
             && summaryEntrySignature s == entrySignature f
             && valueTypes s == M.fromList (concatMap blockDefs (fnBlocks f))
             && nextValue s == 1 + maximum (0:[i | b<-fnBlocks f,(VId i,_)<-blockDefs b])
             && nextBlock s == 1 + maximum (0:[i | b<-fnBlocks f,let BId i=bId b])
             && definitionBlocks s == M.fromList [(v,bId b) | b <- fnBlocks f, (v,_) <- blockDefs b]
             && instructionDefs s == M.fromList defs && all (\(v,n) -> useCount s v == n) (M.toList counts) && summaryFlow s == flow && summaryLoops s == naturalLoops flow

checkEdgeEdits :: IO ()
checkEdgeEdits = do
  let entry = BId 0
      join = BId 1
      dead = BId 2
      predV = VId 0
      x = VId 1
      y = VId 2
      result = VId 3
      branch arg = Block entry [(predV,TPred),(x,TInt),(y,TInt)] []
        (TCondBr predV join [x] join [arg])
      body arg = Fn "edgeArgs" [] TInt entry
        [branch arg, Block join [(result,TInt)] [] (TRet result), Block dead [(VId 4,TInt)] [] (TBr join [VId 4])]
      old = summarize (body y)
      new = carry old (body x)
      atJoin index s = M.findWithDefault [] join (index s)
  check "parallel edges retain independent operands and a disconnected predecessor"
    (atJoin incomingArguments old == [(dead,[VId 4]),(entry,[y]),(entry,[x])])
  check "operand edits refresh incoming arguments without invalidating flow"
    (kept old (body x) && atJoin liveIncomingArguments new == [(entry,[x]),(entry,[x])])

checkVerificationEdits :: IO ()
checkVerificationEdits = do
  let one name args term = Fn name [] TInt (BId 0) [Block (BId 0) args [] term]
      x = VId 0
      target = one "target" [(x,TInt)] (TRet x)
      call = Callee "target" Local [TInt] TInt
      caller = one "caller" [(x,TInt)] (TTailCall call [x])
      literal n = Fn "target" [] TInt (BId 0)
        [Block (BId 0) [(x,TInt)] [Instr (Just (VId 1,TInt)) (OConstInt n)] (TRet (VId 1))]
      program fs = M.fromList [(fnName f, summarize f) | f <- fs]
      baseline = program [caller,target]
      checked p = either error id (checkSummaries W32 p)
      agrees old new = (() <$ recheckSummaries (checked old) new) == verifySummariesWidth W32 new
      noTarget = program [caller]
      differentEntry = program [caller,target {fnResult=TVal, fnBlocks=[Block (BId 0) [(x,TVal)] [] (TRet x)]}]
      tooWide = program [caller,literal (2^(40::Int))]
  check "unchanged and edited functions retain verification agreement"
    (all (agrees baseline) [baseline, program [caller,literal 4], tooWide, noTarget])
  check "incremental verification retains target width checks"
    (either (const True) (const False) (recheckSummaries (checked baseline) tooWide))
  check "adding or changing a local callee invalidates an unchanged caller"
    (all (\old -> agrees old differentEntry &&
      either (const True) (const False) (recheckSummaries (checked old) differentEntry)) [baseline,noTarget])

main :: IO ()
main = do
  checkEdgeEdits
  checkVerificationEdits
  totals <- fmap concat $ mapM run
    [m2Policy, m2Policy {polEarlyLoops = True}, m2Policy {polProfile = Rv32},
     m2Policy {polProfile = Builtin, polFuel = False, polStackCheck = StackStatic}]
  let keptCount = length (filter id totals)
  -- passes do change the shape of these functions: the facts are dropped then
  check "some edit dropped its facts" (keptCount < length totals)
  -- the shape is what decides: the same blocks with another entry are not the same function
  let f = fst (lowerProgram m2Policy prog prog M.empty M.empty) M.! "pick"
      s = summarize f
      other = f {fnEntry = bId (last (fnBlocks f))}
      emptied = f {fnBlocks = [b {bInstrs = []} | b <- fnBlocks f]}
  check "the same function keeps the facts" (kept s f)
  check "an edit of instructions alone keeps them, and they are its facts" (kept s emptied && fresh (carry s emptied) && emptied /= f)
  check "removed operands disappear from the counts" (all (\v -> useCount (carry s emptied) v == useCount (summarize emptied) v)
    [v | b <- fnBlocks f, Instr _ op <- bInstrs b, v <- opUses op])
  check "another entry drops them" (not (kept s other) && fresh (carry s other))
  check "a pure function has no cycle" (not (summaryCyclic s))
  let zero = BId 0
      one = BId 1
      word = VId 0
      literal n = Fn "word" [] TInt zero [Block zero [] [Instr (Just (word, TInt)) (OConstInt n)] (TRet word)]
      fits = summarize (literal 1)
      wide = carry fits (literal (2 ^ (40 :: Int)))
      verify width = verifySummariesWidth width . M.singleton "word"
      duplicate = Fn "branch" [] TInt zero
        [Block zero [] [] (TCondBr word one [] one []), Block one [] [] (TRet word)]
      both = summarize duplicate
      single = carry both (duplicate {fnBlocks = [Block zero [] [] (TBr one []), Block one [] [] (TRet word)]})
  -- A cycle through a vertex of a three-vertex graph has a simple witness
  -- of at most three edges. Enumerate those paths independently of SCCs.
  forM_ [0..511 :: Int] $ \mask -> do
    let edges i = [j | j <- [0..2], testBit mask (3*i+j)]
        returns i = any (elem i) (take 3 (tail (iterate (concatMap edges) [i])))
        graph = [(BId i,map BId (edges i)) | i <- [0..2]]
        flow=analyzeShape (Shape (BId 0) [(n,False,ts) | (n,ts)<-graph])
        -- Enumerate simple paths independently of the flow solver. Reverse
        -- paths make the target the head; a missing target dominates itself.
        paths path = path : concat [paths (j:path) | j<-edges (head path), j `notElem` path]
        allPaths=paths [0]
        expectedDom i=case [S.fromList (map BId path) | path<-allPaths,head path==i] of
          [] -> S.singleton (BId i)
          x:xs -> foldl S.intersection x xs
    check ("reachability and dominance for graph "++show mask)
      (reachable flow==S.fromList [BId (head path) | path<-allPaths] &&
       dominators flow==M.fromList [(BId i,expectedDom i) | i<-[0..2]])
    check ("cycle membership for graph " ++ show mask)
      (cycleBlocks graph == S.fromList [BId i | i <- [0..2], returns i])
  let loop = Block one [] [] (TBr one [])
      disconnected = summarize (duplicate {fnBlocks = [Block zero [] [Instr (Just (word,TInt)) (OConstInt 0)] (TRet word),loop]})
      connected = carry disconnected (duplicate {fnBlocks = [Block zero [] [] (TBr one []),loop]})
  check "unreachable cycles count for inlining but not entry reachability"
    (summaryCycleBlocks disconnected == S.singleton one && not (summaryCyclic disconnected))
  check "an entry edge changes cycle reachability without changing cycle membership"
    (summaryCycleBlocks connected == S.singleton one && summaryCyclic connected)
  check "replacing a definition at the same SSA id invalidates its operation"
    (instructionDefs fits == M.singleton word (OConstInt 1) && instructionDefs wide == M.singleton word (OConstInt (2 ^ (40 :: Int))))
  check "instruction-only edits still get independent width verification"
    (verify W32 fits == Right () && verify W64 wide == Right () && either (const True) (const False) (verify W32 wide))
  check "edge multiplicity survives shared analysis and changes after a branch edit"
    (M.lookup one (edgeCounts (summaryFlow both)) == Just 2 && M.lookup one (edgeCounts (summaryFlow single)) == Just 1)
  putStrLn ("Summary: carried facts equal fresh facts after every pass (" ++ show keptCount ++ " of " ++ show (length totals) ++ " edits kept them)")
  where
    run policy = do
      let (ir, failures) = lowerProgram policy prog prog M.empty M.empty
      check ("lowering: " ++ show failures) (null failures)
      fmap concat $ mapM (\f -> snd <$> foldM step (summarize f, []) (passesWith (policyOptions policy))) (M.elems ir)
    step (s, acc) (name, pass) = do
      let f' = pass s
          s' = carry s f'
      check (name ++ " on " ++ fnName f' ++ ": the carried facts are the function's") (fresh s')
      check (name ++ ": a cycle is a cycle") (summaryCyclic s' == summaryCyclic (summarize f'))
      pure (s', if f' == summaryFn s then acc else kept s f' : acc)
