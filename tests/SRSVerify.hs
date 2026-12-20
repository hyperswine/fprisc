-- Also compiled standalone by the optional verifier CI job. This suite
-- deliberately has no dependency on the Sol VM or its native libraries.
module Main where

import Control.Monad (forM_, unless)
import Control.Monad.Except (runExceptT)
import qualified Data.IntMap.Strict as IM
import Data.List (isPrefixOf)
import Data.Maybe (isNothing)
import qualified Data.Set as S
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..))
import System.Process (readProcessWithExitCode)
import SRS.Engine
import SRS.Graph
import SRS.Spot
import SRS.Syntax

-- Independent finite specifications. Index 0 is always initial, the
-- Boolean in each row is the value of 'finished'. No export from SRS.
type Spec = [(Bool, [(String,Int)])]

shop, retry, stuck, parallel :: Spec
shop = [(False,[("purchase",1)]),(False,[("purchase",2)]),
        (False,[("complete",3)]),(True,[])]
retry = [(False,[("purchase",1),("retry",0)]),
         (False,[("purchase",2),("retry",1)]),shop !! 2,shop !! 3]
stuck = [(False,[])]
parallel = [(False,[("one",1),("two",1)]),(True,[])]

-- The formulas are written separately in each language. Check strong
-- until, initial observation, stuttering at deadlock and nested modalities.
cases :: [(String,String)]
cases =
  [("eventually finished", "<> finished")
  ,("always (finished -> next finished)", "[] (finished -> O finished)")
  ,("next finished", "O finished")
  ,("not finished until finished", "(~ finished) U finished")
  ,("always eventually finished", "[] <> finished")
  ,("always not finished", "[] (~ finished)")]

maude :: FilePath -> Spec -> IO [Bool]
maude executable spec = do
  let numbered = zip [0::Int ..] spec
      q i = "q" ++ show i
      program = unlines $
        ["load model-checker.maude", "mod SRS-TEST is", "  including MODEL-CHECKER .",
         "  ops " ++ unwords (map (q . fst) numbered) ++ " : -> State [ctor] .",
         "  op finished : -> Prop [ctor] ."] ++
        ["  eq " ++ q i ++ " |= finished = " ++ (if b then "true" else "false") ++ " ."
          | (i,(b,_)) <- numbered] ++
        ["  rl [" ++ name ++ show i ++ "] : " ++ q i ++ " => " ++ q j ++ " ."
          | (i,(_,edges)) <- numbered, (name,j) <- edges] ++
        ["endm"] ++
        ["red in SRS-TEST : modelCheck(q0, " ++ f ++ ") ." | (_,f) <- cases] ++ ["quit"]
  (code,out,err) <- readProcessWithExitCode executable ["-no-banner","-no-advise"] program
  let results = [line | line <- lines out, "result " `isPrefixOf` line]
  unless (code == ExitSuccess && null err && length results == length cases)
    (fail (err ++ out))
  mapM verdict results
  where
    verdict "result Bool: true" = pure True
    verdict s | "result ModelCheckResult: counterexample" `isPrefixOf` s = pure False
              | otherwise = fail s

ok :: Action a -> IO a
ok action = runExceptT action >>= either (fail . show) pure

main :: IO ()
main = do
  spot <- lookupEnv "SRS_SPOT"
  oracle <- lookupEnv "SRS_MAUDE"
  let example path = loadModel ("examples/srs/" ++ path ++ ".srs") >>= either fail pure
      inline src = either fail pure (parseClauses "test.srs" src >>= validate)
      check msg b = unless b (fail msg)
  a <- example "shop"
  b <- example "retry"
  c <- inline "init = wait. wait finished = false."
  d <- inline "init = a. a --> b. [one] a --> b. [two] a finished = false. b finished = true."
  props <- map snd . properties <$> inline ("init = a.\n" ++ unlines ["check " ++ f ++ "." | (f,_) <- cases])
  forM_ [("shop",a,shop,[True,True,False,True,True,False]),
         ("retry",b,retry,[False,True,False,False,False,False]),
         ("stuck",c,stuck,[False,True,False,False,False,True]),
         ("parallel",d,parallel,[True,True,True,True,True,False])] $ \(name,m,spec,expected) -> do
    let eng = Engine m reference defaults
    g <- ok (explore eng)
    values <- ok (valuation eng g ["finished"])
    let topology = [(S.member "finished" (values IM.! i),[(label r,j) | (r,j) <- outgoing v])
                   | (i,v) <- IM.toAscList g]
    check (name ++ " graph mismatch " ++ show topology) (topology==spec)
    forM_ oracle $ \path -> do
      results <- maude path spec
      check (name ++ " Maude " ++ show results) (results==expected)
    forM_ spot $ \_ -> do
      results <- mapM (fmap isNothing . ok . checkProperty eng g) props
      check (name ++ " Spot " ++ show results) (results==expected)
      forM_ [True,False] $ \flag -> do
        result <- ok (checkProperty eng g (Truth flag))
        check (name ++ " constant property") (isNothing result == flag)
    putStrLn (name ++ " graph OK")
  forM_ spot $ \_ -> do
    m <- inline "init = a. a --> b. a x = true. b x = false. a y = false. b y = true."
    let eng = Engine m reference defaults
    g <- ok (explore eng)
    let f = And (AP "x") (Next (AP "y"))
    check "two APs" . isNothing =<< ok (checkProperty eng g f)
    check "negated two APs" . not . isNothing =<< ok (checkProperty eng g (Not f))
  putStrLn (if isNothing spot then "Spot skipped (set SRS_SPOT)" else "34 Spot verdicts OK")
  putStrLn (if isNothing oracle then "Maude skipped (set SRS_MAUDE)" else "24 Maude verdicts OK")
