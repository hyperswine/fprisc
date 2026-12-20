module Checks (selfTest) where

import Assembly
import Cases
import Control.Monad (unless, forM_)
import Data.List (nub,sort)

selfTest :: IO ()
selfTest = do
  let check msg p = unless p (fail msg)
      detects name ops = check name (lookup name (suspects ops) == Just 1)
  detects "self-move" ["mov x1, x1"]
  detects "copy-back" ["mv a0, a1","mv a1, a0"]
  detects "duplicate-load" ["ldr x1, [sp, #16]","ldr x1, [sp, #16]"]
  detects "overwritten-store" ["movq %rax, 8(%rsp)","movq %rbx, 8(%rsp)"]
  detects "store-reload" ["sd a0, 16(sp)","ld a0, 16(sp)"]
  detects "branch-next" ["b .Ldone",".Ldone:"]
  check "never cross labels" $ all ((==0) . snd) $
    suspects ["mov x1, x2","loop:","mov x2, x1","b next","other:"]
  check "growth threshold" $ warnings (changes [("insns",1)] [("insns",4)]) == []
  check "revision regression" $ warnings (changes [("insns",1)] [("insns",5)]) == ["insns"]
  check "missing metadata" $ case measure "probe" "" of Left _ -> True; _ -> False
  check "template coverage" $ sort (nub (map rule [0..15])) == sort rules
  let example = Bin Match (Bin Capture (Bin Fields X Y) Y) (Bin Unpack (Lit 1) X)
  check "match and shadowing" (eval 3 7 example == 11 && eval 3 3 example == -2)
  check "exact multiplication" (eval (2^(61::Int)) 8 (Bin Mul X Y) == 2^(64::Int))
  check "composed roots" ([op | seed <- [0..4], Bin op _ _ <- [generate Composed seed]] == compositeOps)
  forM_ [0..127] $ \seed -> forM_ [Classic,Composed] $ \family -> do
    let e = generate family seed
        size = length (operations e)
    check "composed size" (family == Classic || (size >= 4 && size <= 9))
    check "non-decreasing shrink step" $ all ((<length (render e)) . length . render) (smaller e)
    check "oracle arity" $ length (words (snd (program family seed e))) == (if family == Classic then 10 else 16)
