module Main where
import Codegen.IR
import Codegen.Placement (placeTicks)
import Codegen.LoopOptimize (rawLoopEntry, splitInlinedLoop)
import Codegen.Summary (summarize, summaryFn)
import Codegen.Policy
import Codegen.ControlFlow
import Codegen.Expression (lowerProgram)
import Codegen.Verify
import Codegen.Eval
import Core.Syntax
import Core.Primitives (entryTickName)
import Control.Monad (forM_,unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

check label ok=unless ok (error ("tick placement: "++label))
app n=foldl CApp (CVar n)
v=CVar
-- an inlined callee's entry tick, as Inline.hs leaves it
ticked b=CLet "$inlined.tick" (CApp (CVar entryTickName) (CInt 0)) b

prog=M.fromList
  [ -- a self tail loop with an inlined callee in the body and one in the exit arm
    ("loop",(["n","a"],CIf (app "==" [v "n",CInt 0]) (ticked (app "+" [v "a",CInt 1]))
       (ticked (app "loop" [app "-" [v "n",CInt 1],app "+" [v "a",v "n"]])))),
    -- recursion that is not a loop: direct calls to itself in argument position
    ("tree",(["n"],CIf (app "<" [v "n",CInt 2]) (v "n")
       (ticked (app "+" [app "tree" [app "-" [v "n",CInt 1]],app "tree" [app "-" [v "n",CInt 2]]])))),
    -- no recursion: the inlined tick stays, fuel counts the call
    ("helper",(["n"],ticked (app "+" [v "n",CInt 1]))),
    -- a self loop whose body is above the bound keeps its ticks
    ("wide",(["n","a"],CIf (app "==" [v "n",CInt 0]) (v "a")
       (ticked (app "wide" [app "-" [v "n",CInt 1],foldl (\acc i->app "+" [acc,CInt i]) (v "a") [1..1100]]))))]

lower policy=case lowerProgram policy prog prog M.empty M.empty of
  (ir,[])->ir
  (_,failures)->error (show failures)
ticks f=length [() | b<-fnBlocks f,Instr _ OSafepoint<-bInstrs b]
-- fuel and stack probes are the resource events placement decides; every
-- other event, the value and the trap must match exactly
semantic o=o {ocEvents=[e | e<-ocEvents o,case e of EvStackCheck _->False;EvSafepoint _->False;_->True]}
loopTicks f=and [or [True | b<-fnBlocks f,S.member (bId b) (loopBlocks l),Instr _ OSafepoint<-bInstrs b] | l<-naturalLoops (analyze f)]

main=forM_ [m2Policy,m2Policy {polProfile=Rv32},m2Policy {polEarlyLoops=True}] $ \policy->do
  let on=lower policy
      off=lower policy {polTickBatch=False}
      width=policyWidth policy
      formed=polEarlyLoops policy
  let [entry,header,left,right] = map BId [0..3]
      cond = VId 0
      tick = Instr Nothing OSafepoint
      -- One latch ends in a tick. The other charges before a harmless op.
      -- Counting ticks over the merged loop would allow its right arm to spin.
      fork = Fn "fork" ["cond"] TInt entry
        [ Block entry [(cond,TPred)] [tick] (TBr header []),
          Block header [] [] (TCondBr cond left [] right []),
          Block left [] [tick] (TBr header []),
          Block right [] [tick, Instr (Just (VId 1,TInt)) (OConstInt 1)] (TBr header []) ]
  check "fuel on each path through a multi-latch loop"
    (verifyFn M.empty fork == Right () && placeTicks policy {polEarlyLoops=True} fork == fork)
  let [n,raw,one,next,boxed,again] = map VId [0..5]
      count = Fn "count" ["n"] TVal entry
        [ Block entry [(n,TVal)]
            [Instr Nothing OStackCheck,tick,Instr (Just (raw,TInt)) (OUntag n),
             Instr (Just (one,TInt)) (OConstInt 1),Instr (Just (next,TInt)) (OArith Sub raw one),
             Instr (Just (boxed,TVal)) (OTag next),Instr (Just (again,TPred)) (OCmp Gt raw one)]
            (TCondBr again entry [boxed] right []),
          Block right [] [] (TRet boxed) ]
  case rawLoopEntry (summarize count) of
    Nothing -> error "raw loop with conditional back edge was skipped"
    Just split -> do
      check "raw preheader satisfies native entry protocol"
        (verifyFn M.empty split == Right () &&
         bInstrs (head (fnBlocks split)) == [Instr Nothing OStackCheck,tick])
      forM_ [0,1,5] $ \k -> do
        let outcome=evalProgramWidth width (M.singleton "count" split) "count" [RInt k]
        check "only the taken raw back edge charges fuel"
          (ocResult outcome==Right (RInt (min 0 (k-1))) &&
           length [() | EvSafepoint _ <- ocEvents outcome]==fromInteger (max 1 k) &&
           length [() | EvStackCheck _ <- ocEvents outcome]==1)
  let direct = count {fnBlocks =
        [ Block header ps (tick:ins) (TCondBr again left [] right []),
          Block left [] [] (TBr header [boxed]), exit ]
        , fnEntry=header }
        where [Block _ ps (_stack:ins) _,exit]=fnBlocks count
      inlined = summaryFn (splitInlinedLoop (summarize direct))
      run f = evalProgramWidth width (M.singleton "count" f) "count" [RInt 5]
  check "an inlined callee's leading tick runs on every iteration"
    (verifyFn M.empty inlined==Right () && run direct==run inlined &&
     length [() | EvSafepoint _ <- ocEvents (run inlined)]==10)
  check "placed programs verify" (all ((==Right ()) . verifyProgramWidth width) [on,off])
  -- the entry's tick, plus the formed loop's back-edge tick when LoopForm ran
  check "a self loop keeps one tick per iteration" (ticks (on M.! "loop")==(if formed then 2 else 1))
  check "the rollback keeps both inlined ticks" (ticks (off M.! "loop")==ticks (on M.! "loop")+2)
  check "recursion that is not a loop drops its inlined tick" (ticks (on M.! "tree")==1 && ticks (off M.! "tree")==2)
  check "a non-recursive function keeps its inlined tick" (ticks (on M.! "helper")==2)
  check "a body above the bound keeps its ticks" (on M.! "wide"==off M.! "wide" && ticks (on M.! "wide")>=2)
  check "every loop still ticks" (all loopTicks (M.elems on))
  check "disabled fuel is untouched" (lower policy {polProfile=Builtin,polFuel=False,polStackCheck=StackStatic}
    ==lower policy {polProfile=Builtin,polFuel=False,polStackCheck=StackStatic,polTickBatch=False})
  forM_ [0,1,5] $ \n->do
    let args=[RInt n,RInt 3]
    check "loop values, calls and traps match" (semantic (evalProgramWidth width on "loop" args)==semantic (evalProgramWidth width off "loop" args))
    check "tree values, calls and traps match" (semantic (evalProgramWidth width on "tree" [RInt n])==semantic (evalProgramWidth width off "tree" [RInt n]))
    check "placement charges fewer ticks" (length [() | EvSafepoint _<-ocEvents (evalProgramWidth width on "loop" args)]
      <= length [() | EvSafepoint _<-ocEvents (evalProgramWidth width off "loop" args)])
  putStrLn "tick placement: PASS"
