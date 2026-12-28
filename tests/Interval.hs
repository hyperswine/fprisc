module Main where
import Core.Syntax
import Codegen.IR
import Codegen.Policy
import Codegen.Expression (lowerProgram)
import Codegen.Simplify (Options(..),simplifyProgramWith,simplifyFnWith)
import Codegen.Verify (verifyProgramWidth,verifyFn)
import Codegen.Eval
import Control.Monad (unless,forM_)
import qualified Data.Map.Strict as M

check label ok=unless ok (error ("interval: "++label))
app n=foldl CApp (CVar n)

-- count i n acc = if i >= n then acc else count (i + 1) n (acc + i)
-- over i n acc = if i > n then acc else over (i + 1) n acc   (i can reach maxInt: i + 1 must stay checked)
-- fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)
-- twice i n = if i < n then (if i < n then 1 else 2) else 0
prog=M.fromList
  [("count",(["i","n","acc"],CIf (app ">=" [CVar "i",CVar "n"]) (CVar "acc")
      (app "count" [app "+" [CVar "i",CInt 1],CVar "n",app "+" [CVar "acc",CVar "i"]]))),
   ("over",(["i","n","acc"],CIf (app ">" [CVar "i",CVar "n"]) (CVar "acc")
      (app "over" [app "+" [CVar "i",CInt 1],CVar "n",CVar "acc"]))),
   ("fib",(["n"],CIf (app "<" [CVar "n",CInt 2]) (CVar "n")
      (app "+" [app "fib" [app "-" [CVar "n",CInt 1]],app "fib" [app "-" [CVar "n",CInt 2]]]))),
   ("twice",(["i","n"],CIf (app "<" [CVar "i",CVar "n"])
      (CIf (app "<" [CVar "i",CVar "n"]) (CInt 1) (CInt 2)) (CInt 0)))]
-- Assumptions (Precond.assumeAtoms): a test whose failing arm is the dead
-- arm with the assumption text.
assume c body=CIf c body (CErr (assumptionText "stated by the test"))
-- clamp i = assume 0 <= i < 100: i + 1          both bounds: a raw add, no check
-- above n = assume n > 0: n - 1                 one bound: n may be a big integer
-- ratio d x = assume d != 0, 0 <= x < 1000, -8 <= d <= 8: x / d
-- tested i = assume 0 <= i < 100: if i < 50 then i * 2 else 7
-- twiceZero d = assume d != 0: if d != 0 then 1 else 2
-- checked i = if 0 <= i then i else error "no"  a real check: it stays
assumed=M.fromList
  [("clamp",(["i"],assume (app ">=" [CVar "i",CInt 0]) (assume (app "<" [CVar "i",CInt 100]) (app "+" [CVar "i",CInt 1])))),
   ("above",(["n"],assume (app ">" [CVar "n",CInt 0]) (app "-" [CVar "n",CInt 1]))),
   ("ratio",(["d","x"],assume (app "!=" [CVar "d",CInt 0]) (assume (app ">=" [CVar "x",CInt 0]) (assume (app "<" [CVar "x",CInt 1000])
      (assume (app ">=" [CVar "d",CInt (-8)]) (assume (app "<=" [CVar "d",CInt 8]) (app "/" [CVar "x",CVar "d"]))))))),
   ("tested",(["i"],assume (app ">=" [CVar "i",CInt 0]) (assume (app "<" [CVar "i",CInt 100])
      (CIf (app "<" [CVar "i",CInt 50]) (app "*" [CVar "i",CInt 2]) (CInt 7))))),
   ("twiceZero",(["d"],assume (app "!=" [CVar "d",CInt 0]) (CIf (app "!=" [CVar "d",CInt 0]) (CInt 1) (CInt 2)))),
   ("checked",(["i"],CIf (app ">=" [CVar "i",CInt 0]) (CVar "i") (CErr "case: no matching pattern")))]
assumedLowered=let (ir,failures)=lowerProgram m2Policy assumed assumed M.empty M.empty
  in if null failures then ir else error (show failures)
exact fn=[() | OArithVal {} <- operations fn]++[() | OCmpVal {} <- operations fn]++[() | OEqVal {} <- operations fn]
unreachables fn=[m | b<-fnBlocks fn,TUnreachable m<-[bTerm b]]
lowered=let (ir,failures)=lowerProgram m2Policy prog prog M.empty M.empty
  in if null failures then ir else error (show failures)
on =Options False Nothing True (Just W64) False False
off=Options False Nothing True Nothing False False
simplified o=fst (either error id (simplifyProgramWith o lowered))
operations fn=[op | b<-fnBlocks fn,Instr _ op<-bInstrs b]
unchecked fn=[() | OArithU {} <- operations fn]
fits fn=[o | OArithFits o _ _ <- operations fn]
condbrs fn=[() | b<-fnBlocks fn,TCondBr {}<-[bTerm b]]
maxI=4611686018427387903 :: Integer
minI=negate (maxI+1)

-- Hand IR used to check floored division (D8) on OArithU / OKernelArith and
-- exact band/bor/bxor on OBitVal. foldDivisors turns a Div by a literal
-- other than 0 and -1 into OArithU; the evaluator must then agree with
-- native floorDiv, including on negative operands.
progOf fn=M.singleton (fnName fn) fn
evalFn fn=evalProgram (progOf fn) (fnName fn)
divByLitFn name k=Fn name ["x"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TVal)]
     [Instr (Just (VId 1,TInt)) (OUntag (VId 0)),
      Instr (Just (VId 2,TInt)) (OConstInt k),
      Instr (Just (VId 3,TInt)) (OArith Div (VId 1) (VId 2))]
     (TRet (VId 3))]
arithUDivFn=Fn "udiv" ["x","y"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TVal),(VId 1,TVal)]
     [Instr (Just (VId 2,TInt)) (OUntag (VId 0)),
      Instr (Just (VId 3,TInt)) (OUntag (VId 1)),
      Instr (Just (VId 4,TInt)) (OArithU Div (VId 2) (VId 3))]
     (TRet (VId 4))]
kernelDivFn=Fn "kdiv" ["x","y"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TVal),(VId 1,TVal)]
     [Instr (Just (VId 2,TInt)) (OUntag (VId 0)),
      Instr (Just (VId 3,TInt)) (OUntag (VId 1)),
      Instr (Just (VId 4,TInt)) (OKernelArith Div (VId 2) (VId 3))]
     (TRet (VId 4))]
bitValFn name o=Fn name ["x","y"] TVal (BId 0)
  [Block (BId 0) [(VId 0,TVal),(VId 1,TVal)]
     [Instr (Just (VId 2,TVal)) (OBitVal o (VId 0) (VId 1))]
     (TRet (VId 2))]

-- Both outcomes enter b1. Having one predecessor block does not establish
-- either i < n or i >= n there. In particular i=maxInt must still trap.
sameDestination=Fn "sameDestination" ["i","n"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TVal),(VId 1,TVal)]
     [Instr (Just (VId 2,TInt)) (OUntag (VId 0)),
      Instr (Just (VId 3,TInt)) (OUntag (VId 1)),
      Instr (Just (VId 4,TPred)) (OCmp Lt (VId 2) (VId 3))]
     (TCondBr (VId 4) (BId 1) [] (BId 1) []),
   Block (BId 1) []
     [Instr (Just (VId 5,TInt)) (OConstInt 1),
      Instr (Just (VId 6,TInt)) (OArith Add (VId 2) (VId 5))]
     (TRet (VId 6))]

-- Arithmetic step fact propagation: after `v1 = i + 2` and `v1 <= n`, `i + 1`
-- in the dominated arm has `i <= n - 2 <= maxInt - 2` and discharges to OArithU,
-- while `v1 = i + 2` in the entry before the guard stays checked.
stepChainFn=Fn "stepChain" ["i","n"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TInt),(VId 1,TInt)]
     [Instr (Just (VId 2,TInt)) (OConstInt 2),
      Instr (Just (VId 3,TInt)) (OArith Add (VId 0) (VId 2)),
      Instr (Just (VId 4,TPred)) (OCmp Le (VId 3) (VId 1))]
     (TCondBr (VId 4) (BId 1) [] (BId 2) []),
   Block (BId 1) []
     [Instr (Just (VId 5,TInt)) (OConstInt 1),
      Instr (Just (VId 6,TInt)) (OArith Add (VId 0) (VId 5)),
      Instr (Just (VId 7,TPred)) (OCmp Le (VId 6) (VId 1))]
     (TCondBr (VId 7) (BId 3) [] (BId 2) []),
   Block (BId 2) [] [Instr (Just (VId 8,TInt)) (OConstInt 0)] (TRet (VId 8)),
   Block (BId 3) [] [] (TRet (VId 6))]

-- A ladder of guards a_i < a_{i+1}, a_i < b_{i+1}, b_i < a_{i+1} and
-- b_i < b_{i+1}: the fact graph from a_0 to b_k has 2^k paths. The final
-- a_0 < b_k holds by any of them (a_0 - b_k <= -k), so its branch threads.
-- The old search walked every simple path and never finished at this size
-- (QOS's guishell main, 2026-11-03 pin trial); shortest distances do.
ladderK=30 :: Int -- 62 parameters, under the arity ceiling
ladderFn=Fn "ladder" (map show [0..2*ladderK+1]) TInt (BId 0) (guards++[final,yes,no])
  where
    a i=VId i
    b i=VId (ladderK+1+i)
    pairs=concat [[(a i,a (i+1)),(a i,b (i+1)),(b i,a (i+1)),(b i,b (i+1))] | i<-[0..ladderK-1]]
    n=length pairs
    params=[(VId v,TInt) | v<-[0..2*ladderK+1]]
    guards=[Block (BId j) (if j==0 then params else [])
              [Instr (Just (VId (1000+j),TPred)) (OCmp Lt x y)]
              (TCondBr (VId (1000+j)) (BId (j+1)) [] (BId (n+2)) [])
           | (j,(x,y))<-zip [0..] pairs]
    final=Block (BId n) [] [Instr (Just (VId 2000,TPred)) (OCmp Lt (a 0) (b ladderK))]
      (TCondBr (VId 2000) (BId (n+1)) [] (BId (n+2)) [])
    yes=Block (BId (n+1)) [] [Instr (Just (VId 2001,TInt)) (OConstInt 1)] (TRet (VId 2001))
    no=Block (BId (n+2)) [] [Instr (Just (VId 2002,TInt)) (OConstInt 0)] (TRet (VId 2002))

-- Acyclic join-block fact intersection: both arms of b0 establish `i < n`
-- before jumping to join block b3, so `i + 1` in b3 discharges to OArithU.
joinIntersectFn=Fn "joinIntersect" ["c","i","n"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TPred),(VId 1,TInt),(VId 2,TInt)]
     [Instr (Just (VId 3,TPred)) (OCmp Lt (VId 1) (VId 2))]
     (TCondBr (VId 0) (BId 1) [] (BId 2) []),
   Block (BId 1) [] [] (TCondBr (VId 3) (BId 3) [] (BId 4) []),
   Block (BId 2) [] [] (TCondBr (VId 3) (BId 3) [] (BId 4) []),
   Block (BId 3) []
     [Instr (Just (VId 4,TInt)) (OConstInt 1),
      Instr (Just (VId 5,TInt)) (OArith Add (VId 1) (VId 4))]
     (TRet (VId 5)),
   Block (BId 4) [] [Instr (Just (VId 6,TInt)) (OConstInt 0)] (TRet (VId 6))]

-- Natural-loop induction lower bound + cross-block pure sharing:
-- b0 enters header b1 with i = 0; b1 checks i < n; b2 checks i >= 0 (proven by
-- non-decreasing induction i >= 0), increments i' = i + 1 (proven by i < n),
-- and repeats `OUntag v0` which shares b0's dominating `OUntag v0`.
loopInductFn=Fn "loopInduct" ["box","n"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TVal),(VId 1,TInt)]
     [Instr (Just (VId 2,TInt)) (OUntag (VId 0)),
      Instr (Just (VId 3,TInt)) (OConstInt 0)]
     (TBr (BId 1) [VId 3,VId 2]),
   Block (BId 1) [(VId 4,TInt),(VId 5,TInt)]
     [Instr (Just (VId 6,TPred)) (OCmp Lt (VId 4) (VId 1))]
     (TCondBr (VId 6) (BId 2) [] (BId 3) []),
   Block (BId 2) []
     [Instr (Just (VId 7,TInt)) (OConstInt 0),
      Instr (Just (VId 8,TPred)) (OCmp Ge (VId 4) (VId 7))]
     (TCondBr (VId 8) (BId 4) [] (BId 3) []),
   Block (BId 3) [] [] (TRet (VId 5)),
   Block (BId 4) []
     [Instr (Just (VId 9,TInt)) (OUntag (VId 0)),
      Instr (Just (VId 10,TInt)) (OConstInt 1),
      Instr (Just (VId 11,TInt)) (OArith Add (VId 4) (VId 10)),
      Instr (Just (VId 12,TInt)) (OArithU Add (VId 5) (VId 9))]
     (TBr (BId 1) [VId 11,VId 12])]

-- Non-negative producer bounds: OStrLen s >= 0 and BAnd x 255 in 0..255.
producerBoundsFn=Fn "producerBounds" ["s","x"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TVal),(VId 1,TInt)]
     [Instr (Just (VId 2,TInt)) (OStrLen (VId 0)),
      Instr (Just (VId 3,TInt)) (OConstInt 0),
      Instr (Just (VId 4,TPred)) (OCmp Ge (VId 2) (VId 3))]
     (TCondBr (VId 4) (BId 1) [] (BId 2) []),
   Block (BId 1) []
     [Instr (Just (VId 5,TInt)) (OConstInt 255),
      Instr (Just (VId 6,TInt)) (OBit BAnd (VId 1) (VId 5)),
      Instr (Just (VId 7,TInt)) (OConstInt 1),
      Instr (Just (VId 8,TInt)) (OArith Add (VId 6) (VId 7))]
     (TRet (VId 8)),
   Block (BId 2) [] [Instr (Just (VId 9,TInt)) (OConstInt (-1))] (TRet (VId 9))]

-- A constructor field that holds the integer itself (Int amendment A10.3): the
-- load carries the bounds its construction checked. a * 3 + b with both in
-- 0..100 needs no overflow test; a * a with a up to 2^40 still does.
rawFieldFn hi=Fn "rawField" ["r"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TVal)]
     [Instr (Just (VId 1,TVal)) (OField 0 (VId 0)),Instr (Just (VId 2,TInt)) (OIntOfWord 0 hi (VId 1)),
      Instr (Just (VId 3,TVal)) (OField 1 (VId 0)),Instr (Just (VId 4,TInt)) (OIntOfWord 0 hi (VId 3)),
      Instr (Just (VId 5,TInt)) (OArith Mul (VId 2) (VId 2)),
      Instr (Just (VId 6,TInt)) (OArith Add (VId 5) (VId 4))]
     (TRet (VId 6))]
-- The word a field is given, read straight back, is the same integer.
rawRoundTripFn=Fn "rawRoundTrip" ["n"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TInt)]
     [Instr (Just (VId 1,TVal)) (OWordOfInt (VId 0)),Instr (Just (VId 2,TInt)) (OIntOfWord (-9) 9 (VId 1))]
     (TRet (VId 2))]

-- C6 stage 2: a vector read whose fast path is guarded by 0 <= i < view
-- length and whose slow path is the C entry ($vec.get.int traps unless
-- 0 <= i < len). Both arms join in b3, where `i + 1` cannot overflow on
-- a 64-bit target: a view length and a returning entry's index are both
-- below 2^57. `name` picks the callee; a non-vector entry proves nothing.
vectorJoinFn name=Fn "vectorJoin" ["v","i"] TInt (BId 0)
  [Block (BId 0) [(VId 0,TVal),(VId 1,TInt)]
     [Instr (Just (VId 2,TInt)) (OVectorView ViewIntLength (VId 0)),
      Instr (Just (VId 3,TInt)) (OConstInt 0),
      Instr (Just (VId 4,TPred)) (OCmp Ge (VId 1) (VId 3))]
     (TCondBr (VId 4) (BId 1) [] (BId 2) []),
   Block (BId 1) [] [Instr (Just (VId 5,TPred)) (OCmp Lt (VId 1) (VId 2))]
     (TCondBr (VId 5) (BId 3) [] (BId 2) []),
   Block (BId 2) []
     [Instr (Just (VId 6,TVal)) (OTag (VId 1)),
      Instr (Just (VId 7,TVal)) (OCall (Callee name (Foreign "fpr_g_call2") [TVal,TVal] TVal) [VId 6,VId 0])]
     (TBr (BId 3) []),
   Block (BId 3) []
     [Instr (Just (VId 8,TInt)) (OConstInt 1),
      Instr (Just (VId 9,TInt)) (OArith Add (VId 1) (VId 8))]
     (TRet (VId 9))]

-- A String element read behind a stated index range, as Codegen.StringRead
-- lowers it: `i >= 0`, the length fragment of `named` (header test, load,
-- C entry on the miss), `i < length`, then the element fragment of s with
-- its own header test, length load and range tests. `assumedTests` makes
-- the two tests assumptions (dead arms with the assumption text); otherwise
-- they are real checks. `upper` leaves the second test and its length out.
stringIndexFn assumedTests upper named=Fn "byteAt" ["i","s","t"] TVal (BId 0) (
  [Block (BId 0) [(VId 0,TVal),(VId 1,TVal),(VId 30,TVal)]
     [Instr (Just (VId 2,TInt)) (OConstInt 0),Instr (Just (VId 3,TVal)) (OTag (VId 2)),
      Instr (Just (VId 4,TPred)) (OCmpVal Ge (VId 0) (VId 3))]
     (TCondBr (VId 4) (BId (if upper then 1 else 7)) [] (BId 20) [])]
  ++ (if upper then
  [Block (BId 1) [] [Instr (Just (VId 6,TPred)) (OVariantTest 9000 0 named)] (TCondBr (VId 6) (BId 5) [] (BId 4) []),
   Block (BId 5) [] [Instr (Just (VId 7,TAddr)) (OAddress named),Instr (Just (VId 8,TInt)) (OLoad TInt (VId 7) 8)] (TBr (BId 3) [VId 8]),
   Block (BId 4) [] [Instr (Just (VId 9,TVal)) (OCall strlenEntry [named]),Instr (Just (VId 10,TInt)) (OUntag (VId 9))] (TBr (BId 3) [VId 10]),
   Block (BId 3) [(VId 5,TInt)] [Instr (Just (VId 11,TVal)) (OTag (VId 5)),Instr (Just (VId 12,TPred)) (OCmpVal Lt (VId 0) (VId 11))]
     (TCondBr (VId 12) (BId 7) [] (BId 21) []),
   Block (BId 21) [] [] bad] else [])
  ++
  [Block (BId 7) [] [Instr (Just (VId 13,TInt)) (OUntag (VId 0)),Instr (Just (VId 15,TPred)) (OVariantTest 9000 0 (VId 1))]
     (TCondBr (VId 15) (BId 10) [] (BId 9) []),
   Block (BId 10) []
     [Instr (Just (VId 16,TAddr)) (OAddress (VId 1)),Instr (Just (VId 17,TInt)) (OLoad TInt (VId 16) 8),
      Instr (Just (VId 18,TInt)) (OConstInt 0),Instr (Just (VId 19,TPred)) (OCmp Ge (VId 13) (VId 18))]
     (TCondBr (VId 19) (BId 11) [] (BId 9) []),
   Block (BId 11) [] [Instr (Just (VId 20,TPred)) (OCmp Lt (VId 13) (VId 17))] (TCondBr (VId 20) (BId 12) [] (BId 9) []),
   Block (BId 12) [] [Instr (Just (VId 21,TAddr)) (OIndexByte (VId 16) (VId 13)),Instr (Just (VId 22,TInt)) (OLoadByte (VId 21) 16)] (TBr (BId 8) [VId 22]),
   Block (BId 9) [] [Instr (Just (VId 24,TVal)) (OCall (Callee "String.at" (Foreign "fpr_g_charAt_call2") [TVal,TVal] TVal) [VId 1,VId 0]),
                     Instr (Just (VId 25,TInt)) (OUntag (VId 24))] (TBr (BId 8) [VId 25]),
   Block (BId 8) [(VId 14,TInt)] [Instr (Just (VId 26,TVal)) (OTag (VId 14))] (TRet (VId 26)),
   Block (BId 20) [] [] bad])
  where bad=TUnreachable (if assumedTests then assumptionText "stated by the test" else "case: no matching pattern")
        strlenEntry=Callee "String.len" (Foreign "fpr_g_strlen_call1") [TVal] TVal

-- Floor division can round a product outside the tagged range. Keep the
-- numerator dynamic so constant folding cannot hide a bad interval proof.
floorChecks width = do
  let v = VId
      b = BId
      int n = Instr (Just (v n,TInt))
      lit n k = int n (OConstInt k)
      predAt n op x y = Instr (Just (v n,TPred)) (OCmp op (v x) (v y))
      branch n yes = TCondBr (v n) (b yes) [] (b 3) []
      fallback = Block (b 3) [] [] (TRet (v 0))
      run f = fst (either error id (simplifyFnWith (Options False Nothing True (Just width) False False) M.empty f))
      checked op f = any (\o -> case o of OArith a _ _ -> a == op; _ -> False) (operations (run f))
      offset = Fn "offset" ["m"] TInt (b 0)
        [Block (b 0) [(v 1,TInt)] [lit 0 0,lit 2 10,lit 3 5,predAt 10 Le 1 0] (branch 10 4),
         Block (b 4) [] [int 4 (OArithU Div (v 1) (v 2)),int 5 (OArith Sub (v 4) (v 3)),predAt 6 Le 5 0] (branch 6 1),
         Block (b 1) [] [int 7 (OArith Mul (v 5) (v 2))] (TRet (v 7)),fallback]
      threshold cmp = Fn "threshold" ["x"] TInt (b 0)
        [Block (b 0) [(v 9,TInt)] [lit 0 0,lit 1 (fst (intBounds width)),lit 2 10,lit 3 9,
          int 4 (OArithU Add (v 1) (v 3)),int 5 (OArithU Div (v 4) (v 2)),predAt 6 cmp 5 9] (branch 6 2),
         Block (b 2) [] [int 7 (OArith Mul (v 9) (v 2)),int 8 (OArith Sub (v 7) (v 3))] (TRet (v 8)),fallback]
      -- RawInts emits a fit branch, with unchecked arithmetic only on
      -- the success edge. A bad proof here silently disables promotion.
      asFit fn = fn {fnBlocks = concatMap fitBlock (fnBlocks fn)}
      fitBlock block = case reverse (bInstrs block) of
        Instr dest (OArith op x y) : rest | TRet _ <- bTerm block ->
          [block {bInstrs = reverse rest ++ [Instr (Just (v 11,TPred)) (OArithFits op x y)],
                  bTerm = branch 11 5},
           Block (b 5) [] [Instr dest (OArithU op x y)] (bTerm block)]
        _ -> [block]
      keepsFit f = any (\o -> case o of OArithFits {} -> True; _ -> False) (operations (run (asFit f)))
      productOf k = Fn "productOf" ["x"] TInt (b 0)
        [Block (b 0) [(v 1,TInt)] [lit 2 k,int 3 (OArith Div (v 1) (v 2)),
          int 4 (OArith Mul (v 3) (v 2))] (TRet (v 4))]
  check "C1: x >= q-5 does not make x*10 safe" (checked Mul offset)
  check "C2: floor threshold equality may underflow" (checked Sub (threshold Le))
  check "C2: strict comparison covers rounding loss" (not (checked Sub (threshold Lt)))
  check "C1/C2: retain promotion branches" (all keepsFit [offset,threshold Le])
  check "C3: floor product may overflow at either end" (all (checked Mul . productOf) [3,-5])
  check "C3: aligned floor product remains safe" (not (checked Mul (productOf 8)))

main=do
  forM_ [W32,W64] $ \width->do
    floorChecks width
    let original=M.singleton "sameDestination" sameDestination
        candidate=fst (either error id (simplifyProgramWith (Options False Nothing True (Just width) False False) original))
        (lo,hi)=intBounds width
    check "convergent branch verifies before and after" (all ((==Right ()) . verifyProgramWidth width) [original,candidate])
    check "convergent branch cannot discharge overflow" (null (unchecked (candidate M.! "sameDestination")))
    forM_ [(0,1),(5,1),(hi,hi),(lo,lo)] $ \(i,n)->do
      let before=evalProgramWidth width original "sameDestination" [RInt i,RInt n]
          after=evalProgramWidth width candidate "sameDestination" [RInt i,RInt n]
      check "both outcomes preserve real answers and exact traps" (before==after)
      check "independent answer excludes a stuck evaluator" (if i==hi then case ocResult after of Left (Trap _)->True;_->False else ocResult after==Right (RInt (i+1)))
  -- assumptions are facts for the range pass and emit nothing
  let facts=fst (either error id (simplifyProgramWith on assumedLowered))
      trusted=fst (either error id (simplifyProgramWith off assumedLowered))
      answer program name args=ocResult (evalProgram program name (map RInt args))
  check "assumed programs verify" (all ((==Right ()) . verifyProgramWidth W64) [assumedLowered,facts,trusted])
  forM_ ["clamp","above","ratio","tested","twiceZero"] $ \name->do
    check (name++": no assumption test or dead arm is left") (null (unreachables (facts M.! name)) && null (unreachables (trusted M.! name)))
    check (name++": without the range pass the assumption still emits nothing") (null [() | OCmpVal {}<-operations (trusted M.! name)] || name=="tested")
  check "clamp: a bounded exact add is one raw add" (null (exact (facts M.! "clamp")) && length (unchecked (facts M.! "clamp"))==1 && null (condbrs (facts M.! "clamp")))
  check "above: one bound does not make a small Int; the exact subtraction stays" (length [() | OArithVal {}<-operations (facts M.! "above")]==1)
  check "ratio: a bounded quotient by a divisor known not to be zero is a raw division" (null (exact (facts M.! "ratio")) && length (unchecked (facts M.! "ratio"))==1)
  check "tested: the comparison and the product of bounded values are raw" (null (exact (facts M.! "tested")) && length (condbrs (facts M.! "tested"))==1)
  check "twiceZero: the repeated test against zero is decided" (null (condbrs (facts M.! "twiceZero")) && null (exact (facts M.! "twiceZero")))
  check "checked: a real check keeps its test and its dead arm" (length (condbrs (facts M.! "checked"))==1 && length (unreachables (facts M.! "checked"))==1)
  forM_ [("clamp",[0]),("clamp",[99]),("above",[1]),("above",[maxI]),("above",[2^(70::Int)]),("ratio",[3,999]),("ratio",[-8,999]),("ratio",[-1,0]),("ratio",[7,5]),
         ("tested",[0]),("tested",[49]),("tested",[50]),("tested",[99]),("twiceZero",[5]),("twiceZero",[-3]),("checked",[4])] $ \(name,args)->do
    check (name++show args++": the same answer before and after, with and without the range pass")
      (answer assumedLowered name args==answer facts name args && answer facts name args==answer trusted name args
        && case answer facts name args of Right _->True;_->False)
  check "the answers are the arithmetic's" (answer facts "clamp" [99]==Right (RInt 100) && answer facts "above" [2^(70::Int)]==Right (RInt (2^(70::Int)-1))
    && answer facts "ratio" [-8,999]==Right (RInt (-125)) && answer facts "tested" [49]==Right (RInt 98))
  -- a false assumption is caught where it is still a test: the lowered
  -- program stops with the assumption's text
  forM_ [("clamp",[100]),("clamp",[-1]),("above",[0]),("ratio",[0,1]),("twiceZero",[0])] $ \(name,args)->
    check (name++show args++": the lowered program stops on a false assumption")
      (case answer assumedLowered name args of Left (Trap m)->isAssumption m;_->False)
  -- FPR_ASSUME_CHECK=1: each assumption stays a test that traps
  let kept=fst (either error id (simplifyProgramWith (Options False Nothing True (Just W64) False True) assumedLowered))
  check "the check mode verifies" (verifyProgramWidth W64 kept==Right ())
  check "the check mode keeps both of clamp's assumptions as traps" (length (unreachables (kept M.! "clamp"))==2)
  check "the check mode answers as before where the assumptions hold" (answer kept "clamp" [5]==Right (RInt 6) && answer kept "ratio" [-8,999]==Right (RInt (-125)))
  forM_ [("clamp",[100]),("clamp",[-1]),("above",[0]),("ratio",[0,1]),("ratio",[9,1]),("twiceZero",[0])] $ \(name,args)->
    check (name++show args++": the check mode stops on a false assumption")
      (case answer kept name args of Left (Trap m)->isAssumption m;_->False)
  let fast=simplified on
      slow=simplified off
  check "both pipelines verify" (verifyProgramWidth W64 fast==Right () && verifyProgramWidth W64 slow==Right ())
  -- exact Int (v1.0): the loops' raw-word copies (Codegen.RawInts) carry
  -- a stated index range reaches a String read's own range tests
  let stringIndex a u n=fst (either error id (simplifyFnWith on M.empty (stringIndexFn a u n)))
      lengthCalls fn=[() | OCall c _<-operations fn,calleeName c=="String.len"]
      loads fn=[() | OLoad {}<-operations fn]
      inRange=stringIndex True True (VId 1)
      checkedRange=stringIndex False True (VId 1)
      otherString=stringIndex True True (VId 30)
      lowerOnly=stringIndex True False (VId 1)
  check "string index functions verify" (all ((==Right ()) . verifyFn M.empty) (stringIndexFn True True (VId 1):[inRange,checkedRange,otherString,lowerOnly]))
  check "an assumed 0 <= i < len s: the read keeps its header test alone, and the stated length is not read"
    (length (condbrs inRange)==1 && null (lengthCalls inRange) && null (loads inRange) && null (unreachables inRange) && null (exact inRange))
  check "a checked 0 <= i < len s: both checks and the length stay, the read's range tests go"
    (length (condbrs checkedRange)==4 && length (lengthCalls checkedRange)==1 && length (loads checkedRange)==1 && length (unreachables checkedRange)==2)
  check "a length of another String bounds nothing: the read keeps its upper test, the stated length is still not read"
    (length (condbrs otherString)==2 && null (lengthCalls otherString) && length (loads otherString)==1)
  check "a lower bound alone: i may be a big integer, so the untagged word keeps both range tests"
    (length (condbrs lowerOnly)==3 && length (loads lowerOnly)==1)
  -- the proofs; each `+` is a fit test (OArithFits) and an unchecked add
  check "count's guarded i + 1 discharges" (length (unchecked (fast M.! "count"))==2 && fits (fast M.! "count")==[Add])
  check "nothing discharges without the pass" (all (null . unchecked) (M.elems slow))
  check "fib is no loop: no raw copy, its exact operations stay" (null (unchecked (fast M.! "fib")) && null (fits (fast M.! "fib")))
  check "the accumulator add keeps its check" (fits (fast M.! "count")==[Add])
  check "over's i + 1 can leave the range at the last iteration: it keeps its fit test"
    (Add `elem` fits (fast M.! "over"))
  check "the twice-tested comparison's inner branch is threaded"
    (length (condbrs (fast M.! "twice"))==1 && length (condbrs (slow M.! "twice"))==2)
  -- Arithmetic step chains, join intersection, loop induction, producer bounds, and cross-block sharing
  let (stepSimpl,_)=either error id (simplifyFnWith on M.empty stepChainFn)
      (joinSimpl,_)=either error id (simplifyFnWith on M.empty joinIntersectFn)
      (loopSimpl,_)=either error id (simplifyFnWith on M.empty loopInductFn)
      (prodSimpl,_)=either error id (simplifyFnWith on M.empty producerBoundsFn)
      (rawSmall,_)=either error id (simplifyFnWith on M.empty (rawFieldFn 100))
      (rawLarge,_)=either error id (simplifyFnWith on M.empty (rawFieldFn (2^(40::Int))))
      (rawBack,_)=either error id (simplifyFnWith on M.empty rawRoundTripFn)
  check "stepChain verifies and discharges dominated i + 1 and i + 1 <= n"
    (verifyFn M.empty stepSimpl==Right ()
     && length (unchecked stepSimpl)==1
     && length [() | OArith Add _ _<-operations stepSimpl]==1
     && length (condbrs stepSimpl)==1)
  check "joinIntersect verifies and discharges i + 1 after acyclic join"
    (verifyFn M.empty joinSimpl==Right () && length (unchecked joinSimpl)==1)
  check "loopInduct verifies, threads i >= 0 induction guard, discharges i + 1, and shares OUntag across blocks"
    (verifyFn M.empty loopSimpl==Right ()
     && length (condbrs loopSimpl)==1
     && length (unchecked loopSimpl)==2
     && length [() | OUntag _<-operations loopSimpl]==1)
  check "producerBounds verifies, threads OStrLen >= 0, and discharges masked add"
    (verifyFn M.empty prodSimpl==Right ()
     && null (condbrs prodSimpl)
     && length (unchecked prodSimpl)==1)
  check "a raw field's declared bounds discharge its arithmetic, and only as far as they reach"
    (verifyFn M.empty rawSmall==Right () && length (unchecked rawSmall)==2 && null [() | OArith {}<-operations rawSmall]
     && verifyFn M.empty rawLarge==Right () && null (unchecked rawLarge))
  check "a field's word read straight back is the integer it was made of"
    (verifyFn M.empty rawBack==Right () && null [() | OWordOfInt _<-operations rawBack] && null [() | OIntOfWord {}<-operations rawBack])
  -- the evaluator sees the same results, traps and texts before and after
  forM_ [("count",[RInt 0,RInt 1000000,RInt 0]),("count",[RInt 5,RInt 5,RInt 7]),
         ("fib",[RInt 20]),("twice",[RInt 3,RInt 4]),("twice",[RInt 9,RInt 4])] $ \(fn,args)->
    -- a loop's raw copy enters through a new entry that checks the stack
    -- once (as Codegen.LoopOptimize does: the frame is constant); every other
    -- event, the result and every trap text are the same
    check (fn++" evaluates identically") (sansStack (evalProgram lowered fn args)==sansStack (evalProgram fast fn args))
  check "count computes" (ocResult (evalProgram fast "count" [RInt 0,RInt 1000000,RInt 0])==Right (RInt 499999500000))
  check "the last iteration steps past the small range exactly"
    (ocResult (evalProgram fast "over" [RInt (maxI-1),RInt maxI,RInt 0])==Right (RInt 0))
  check "a discharged counter reaches maxInt exactly without trapping"
    (ocResult (evalProgram fast "count" [RInt (maxI-1),RInt maxI,RInt 0])==Right (RInt (maxI-1)))
  let (ladderSimpl,_)=either error id (simplifyFnWith on M.empty ladderFn)
  check "ladder: the 2^30-path guard threads (shortest distances, not path search)"
    (verifyFn M.empty ladderSimpl==Right () && length (condbrs ladderSimpl)==4*ladderK)
  let vectorJoin w name=fst (either error id (simplifyFnWith (Options False Nothing True (Just w) False False) M.empty (vectorJoinFn name)))
  check "vectorJoin: the joined i + 1 discharges on W64 after a view or a returning $vec.get"
    (verifyFn M.empty (vectorJoin W64 "$vec.get.int")==Right () && length (unchecked (vectorJoin W64 "$vec.get.int"))==1)
  check "vectorJoin: W32 has no address-space cap, so i + 1 stays checked"
    (null (unchecked (vectorJoin W32 "$vec.get.int")))
  check "vectorJoin: a call that is not a vector entry proves nothing about i"
    (null (unchecked (vectorJoin W64 "$vec.len")) && null (unchecked (vectorJoin W64 "String.get")))
  -- Floored division on proven-safe OArithU, OKernelArith, and OArithVal-style
  -- negatives; minInt / -1 overflows the small range (exact Int promotes in
  -- the runtime, but these untagged forms trap so a wrong proof is visible).
  let (halfSimpl,_)=either error id (simplifyFnWith on M.empty (divByLitFn "half" 2))
      floorCases=[((-7),2,(-4)),((-7),(-2),3),(7,(-2),(-4)),((-8),2,(-4)),(7,2,3),(0,2,0)]
      p100=2^(100::Int)
  check "foldDivisors discharges / 2 to OArithU Div"
    (verifyFn M.empty halfSimpl==Right () && length [() | OArithU Div _ _<-operations halfSimpl]==1 && null [() | OArith Div _ _<-operations halfSimpl])
  forM_ floorCases $ \(a,b,q) -> do
    check ("OArithU Div "++show a++"/"++show b++" is floored")
      (ocResult (evalFn arithUDivFn [RInt a,RInt b])==Right (RInt q))
    check ("OKernelArith Div "++show a++"/"++show b++" is floored")
      (ocResult (evalFn kernelDivFn [RInt a,RInt b])==Right (RInt q))
    check ("discharged / 2 of "++show a++" is floored")
      (b==2 && ocResult (evalFn halfSimpl [RInt a])==Right (RInt q) || b/=2)
  check "OArithU Div by zero still traps"
    (ocResult (evalFn arithUDivFn [RInt 1,RInt 0])==Left (Trap "division by zero"))
  check "OArithU minInt / -1 is the exact quotient (unbounded, like Add overflow)"
    (ocResult (evalFn arithUDivFn [RInt minI,RInt (-1)])==Right (RInt (maxI+1)))
  check "OKernelArith minInt / -1 traps as a kernel overflow"
    (case ocResult (evalFn kernelDivFn [RInt minI,RInt (-1)]) of Left (Trap msg) -> prefix "Int overflow in a vector kernel" msg; _ -> False)
  -- OBitVal: two's-complement infinite, including values outside the small range
  let bandP=bitValFn "band" BAnd
      borP=bitValFn "bor" BOr
      bxorP=bitValFn "bxor" BXor
  check "OBitVal band on small negatives" (ocResult (evalFn bandP [RInt (-7),RInt 3])==Right (RInt 1))
  check "OBitVal bor on small negatives" (ocResult (evalFn borP [RInt (-7),RInt 3])==Right (RInt (-5)))
  check "OBitVal bxor on small negatives" (ocResult (evalFn bxorP [RInt (-7),RInt 3])==Right (RInt (-6)))
  check "OBitVal band mixed small and bigint" (ocResult (evalFn bandP [RInt (p100+7),RInt 15])==Right (RInt 7))
  check "OBitVal band demotes to 0" (ocResult (evalFn bandP [RInt p100,RInt 255])==Right (RInt 0))
  check "OBitVal bxor of a bignum with itself demotes to 0" (ocResult (evalFn bxorP [RInt p100,RInt p100])==Right (RInt 0))
  check "OBitVal bor keeps a bignum" (ocResult (evalFn borP [RInt p100,RInt 7])==Right (RInt (p100+7)))
  check "OBitVal band of -1 and a bignum is the bignum" (ocResult (evalFn bandP [RInt (-1),RInt p100])==Right (RInt p100))
  putStrLn "Interval discharge: guarded-counter proofs, step chains, join intersection, loop induction, producer bounds, the path ladder, the vector length cap, cross-block sharing, evaluator differential, floored OArithU/OKernelArith division and OBitVal PASS"
  where prefix p s=take (length p) s==p
        sansStack o=o {ocEvents=[e | e<-ocEvents o, case e of EvStackCheck _->False; _->True]}
