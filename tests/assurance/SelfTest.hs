-- Intent: exercise the failure path on every run, even with a correct
-- compiler. The injected defects live only in these test callbacks.
module SelfTest (selfTest) where

import Control.Monad (unless)
import Data.List (isInfixOf)
import Programs
import Runner
import System.FilePath
import System.IO.Error (tryIOError)

selfTest :: FilePath -> IO ()
selfTest dir = do
  let ensure label ok = unless ok (fail ("assurance self-test: " ++ label))
      inner = Node Fold X (Lit 7)
      large = Node Plus (Node Times X (Lit 7)) inner
      expected e = snd (program Valid e)
      -- A simpler program also fails, but at a different stage. Accepting
      -- it as the reduction would turn wrong code into a type error.
      faulty Valid e | Fold `elem` features e = pure (Just WrongOutput)
                     | otherwise = pure (Just (BuildFailed 1))
      faulty _ _ = pure Nothing
      accepts UnknownName _ = pure (Just Accepted)
      accepts _ _ = pure Nothing
      files = dir </> "regressions"
  ensure "ordered fold oracle" (expected inner == "-323 7 117 557\n")
  ensure "root coverage" ([op | Trace _ (Node op _ _) <- map generate [0..15]] == ops)
  ensure "all mutations" (all (\v -> v `elem` map mutation [0..15]) [BadCondition,UnknownName,LostOwner,CopiedOwner])
  ensure "persistent collision snapshots" ("verifyMap" `isInfixOf` fst (program Valid (generate 0)))
  ensure "UTF-8 byte counts" (expected (Node Utf8 X X) == "2 4 5 9\n")
  small <- regression dir "wrong" faulty Valid WrongOutput large
  ensure "preserve failure class" (small == Node Fold X X)
  source <- readFile (files </> "wrong.fpr")
  oracle <- readFile (files </> "wrong.expected")
  ensure "recompute reduced expectation" ((source,oracle) == program Valid small && oracle /= expected large)
  bad <- regression dir "accepted" accepts UnknownName Accepted large
  refusal <- readFile (files </> "accepted.refused")
  broken <- readFile (files </> "accepted.fpr")
  ensure "retain invalidity" (bad == X && (broken,refusal) == program UnknownName bad)
  unstable <- tryIOError (regression dir "unstable" accepts Valid WrongOutput large)
  ensure "intermittent result must fail" (case unstable of
    Left err -> "unstable failure" `isInfixOf` show err
    Right _ -> False)
