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
  forM_ [0..127] $ \seed -> do
    let e = generate seed
    check "non-decreasing shrink step" $ all ((<length (render e)) . length . render) (smaller e)
    check "oracle arity" $ length (words (snd (program seed e))) == 10
