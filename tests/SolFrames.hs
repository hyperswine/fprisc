module Main where

import Control.Exception (bracket)
import Control.Monad (forM_, unless)
import Data.Array (listArray, (!))
import Data.IORef
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Sol.Bytecode
import Sol.Lang (Core (CVar))
import Sol.Txn (newTx, txCleanup)
import Sol.VM
import System.IO.Error (tryIOError)

fn ar slots ops = Fn ar slots (listArray (0,length ops - 1) ops)
program = M.fromList
  [ ("zero", fn 0 0 [TailCall "start" []])
  , ("start", fn 0 4 [LoadI 0 7, LoadI 1 30, Call 2 "id" [1], Call 3 "flip" [0,2], Ret 3])
  , ("id", fn 1 1 [Ret 0])
  , ("flip", fn 2 2 [TailCall "sub" [1,0]])
  , ("sub", fn 2 3 [Arith2 OSub 2 0 1, Ret 2])
  , ("partial", fn 0 5 [MkPap 0 "sub", LoadI 1 25, Apply 2 0 1, LoadI 3 2, Apply 4 2 3, Ret 4])
  , ("branch", fn 1 2 [Jz 0 2, LoadI 1 23, Ret 1])
  , ("loop", fn 3 6 [LoadI 3 1, Arith2 OLt 4 0 3, Jz 4 4, Ret 1,
                    Arith2 OSub 5 0 3, TailCall "loop" [5,2,1]])
  , ("bad", fn 0 1 [Call 0 "id" [], Ret 0])
  ]

expect msg ok = unless ok (error msg)
refuse msg action = do
  result <- tryIOError action
  expect msg (case result of Left e -> msg `isInfixOf` show e; Right _ -> False)

main :: IO ()
main = bracket newTx txCleanup $ \tx ->
  bracket newActorRuntime shutdownActorRuntime $ \actors -> do
    let linked = linkCalls M.empty program
        code = fnCode (linked M.! "start")
    expect "identity and forwarding sites should link"
      (case (code ! 2,code ! 3) of (ReturnArg 2 1,ForwardCall 3 "sub" [2,0]) -> True; _ -> False)
    let backEdge p = fnCode (p M.! "loop") ! 5
        eligible = M.singleton "loop" (["n","x","y"], CVar "x")
    expect "non-tabled self calls should link"
      (case backEdge linked of Recur [5,2,1] -> True; _ -> False)
    expect "eligible tail calls must still probe the table"
      (case backEdge (linkCalls eligible program) of TailCall "loop" _ -> True; _ -> False)
    forM_ [program,linked] $ \prog -> do
      fuel <- newIORef fuelQuantum
      preempts <- newIORef 0
      let env = VMEnv "" "" M.empty M.empty prog M.empty Nothing Nothing Nothing M.empty fuel preempts tx actors Nothing
          run = execFn env
          answer name args = do
            value <- run name args
            expect name (case value of VInt 23 -> True; _ -> False)
      answer "zero" []
      ticks <- readIORef fuel
      expect "one tick per entry" (ticks == fuelQuantum - 5)
      answer "partial" []
      answer "branch" [vTrue]
      refuse "read of unwritten slot r1" (run "branch" [vFalse])
      refuse "call id: arity mismatch" (run "bad" [])
      answer "loop" [VInt 100001,VInt 2,VInt 23]
      switches <- readIORef preempts
      expect "deep tail calls still use fuel" (switches == 100001 `div` fuelQuantum)
    putStrLn "Sol frames and forwarding PASS"
