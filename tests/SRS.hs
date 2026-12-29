-- Intent: the SRS frontend, both matchers, budgets, traces and the Spot
-- protocol on examples with answers worked out by hand. The driver itself is
-- compared with an independent engine in tests/SRSDifferential.hs.
module Main where

import Control.Exception (bracket)
import Control.Monad (forM_, unless)
import Control.Monad.Except (runExceptT)
import Data.Either (isLeft)
import qualified Data.IntMap.Strict as IM
import Data.List (isInfixOf)
import Data.Word (Word64)
import System.Directory (getTemporaryDirectory, removeFile, setPermissions, emptyPermissions, setOwnerReadable, setOwnerExecutable)
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.FilePath (takeFileName)
import System.IO (openTempFile, hClose, hPutStrLn)
import System.Timeout (timeout)
import SRS.Syntax
import SRS.Engine
import SRS.Graph
import SRS.Main (Options(..), options, replayTrace, simulate)
import SRS.Spot (checkProperty, parseReply)
import SRS.Bytecode (withVM)

assert :: String -> Bool -> IO ()
assert msg pass = unless pass (fail msg)

ok :: Action a -> IO a
ok a = runExceptT a >>= either (fail . show) pure

reject :: String -> (Problem -> Bool) -> Action a -> IO ()
reject name p action = runExceptT action >>= \result ->
  assert name (either p (const False) result)

invalid, limited :: Problem -> Bool
invalid (Invalid _) = True
invalid _ = False
limited (Inconclusive _) = True
limited _ = False

parseModel :: String -> Either String Model
parseModel s = parseClauses "inline.srs" s >>= validate

load :: String -> IO Model
load path = loadModel ("examples/srs/" ++ path ++ ".srs") >>= either fail pure

inline :: String -> IO Model
inline = either fail pure . parseModel

engine :: Model -> Engine
engine m = Engine m reference defaults

frontend :: IO ()
frontend = do
  forM_ [("init = X.", "ground"),("init = a. a --> X.", "unbound"),
         ("a --> a.", "missing init"),("init = a. init = b.", "multiple"),
         ("init = a. a --> b. [a] check next ready. [a]","duplicate"),
         ("init = 4097.", "4096"), ("init = a. check always (.", "inline.srs"),
         ("init = a. # comment\nbad = X.", "inline.srs:2:1")] $ \(src,msg) ->
    assert src (either (isInfixOf msg) (const False) (parseModel src))
  grouped <- inline "init = a::b::[] (c d) s(1). check not a and b or c -> next d until e."
  assert "term grouping" (render (start grouped) == "[a b] (c d) 2")
  assert "LTL precedence" (map snd (properties grouped) ==
    [Or (Not (Or (And (Not (AP "a")) (AP "b")) (AP "c"))) (Until (Next (AP "d")) (AP "e"))])
  -- Same-line list-headed rule must not be stolen as a label for the prior rule.
  sameLine <- inline "init = a. a --> [x]. [x] --> [y]."
  assert "same-line list lhs" (length (transitions sameLine) == 2 && map label (transitions sameLine) == ["@1","@2"])
  -- Keywords at LHS start backtrack cleanly when followed by rule syntax.
  kwRules <- inline "init = init ready. init ready --> check ok. check ok --> import done. import done = done."
  assert "keyword-headed rules" . (==["done"]) =<< ok (simulate (engine kwRules) Nothing)
  tmp <- getTemporaryDirectory
  bracket (openTempFile tmp "srs-cycle.srs") (removeFile . fst) $ \(path,h) -> do
    hPutStrLn h ("import \"" ++ takeFileName path ++ "\".")
    hClose h
    result <- loadModel path
    assert "import cycle" (either (isInfixOf "import cycle") (const False) result)
  -- Missing import returns Left rather than throwing an uncaught IOException.
  bracket (openTempFile tmp "srs-missing.srs") (removeFile . fst) $ \(path,h) -> do
    hPutStrLn h "import \"definitely-missing-srs-file.srs\"."
    hClose h
    result <- loadModel path
    assert "missing import returns Left" (isLeft result)

-- Generate trees paired with their independently known normal forms.
-- Equal operands deliberately enable both transitions to the same state.
tree :: Int -> Word64 -> (Term,Term)
tree depth s
  | depth == 0 = (leaf,leaf)
  | otherwise = case s `mod` 5 of
      0 -> (sequenceTerm [atom "wrap",x],a)
      1 -> (sequenceTerm [atom "pair",x,y],sequenceTerm [atom "pair",a,b])
      2 -> (Node "$cons" [x,y],Node "$cons" [a,b])
      3 -> (Node "s" [x],Node "s" [a])
      _ -> (leaf,leaf)
  where
    leaf = atom (["z","blue","green","$nil","δ"] !! fromIntegral (s `mod` 5))
    (x,a) = tree (depth-1) (advance s)
    (y,b) = tree (depth-1) (advance (s+47))
    advance n = n * 6364136223846793005 + 1442695040888963407

parity :: IO ()
parity = do
  m <- inline $ unlines
    [ "init = a b choose."
    , "wrap X = X."
    , "X Y choose ready = true."
    , "X Y choose --> Y X choose. [swap]"
    , "X X choose --> X X choose. [same]" ]
  let state x y = sequenceTerm [x,y,atom "choose"]
  withVM m $ \vm -> forM_ [0..511] $ \i -> do
    let (x,a) = tree 4 i
        (y,b) = if i `mod` 3 == 0 then (x,a) else tree 4 (i*43+9)
        expected = [("swap",state b a)] ++ [("same",state a b) | a == b]
    forM_ [("ref",reference),("vm",vm)] $ \(name,fn) -> do
      let eng = Engine m fn defaults
      t <- ok (normal eng (state x y))
      edges <- ok (successors eng t)
      ready <- ok (observe eng t "ready")
      assert (name ++ " case " ++ show i) (t==state a b && ready &&
        [(label r,u) | (r,u) <- edges] == expected)
  putStrLn "512 generated normal forms, observations and labeled successor lists passed on both engines"

-- The example models: reachable graphs on both engines, without a checker.
examples :: IO ()
examples = do
  forM_ [("light",3,3),("mutex",8,14),("river",16,40),("dining",6,8),("queue",3,4)] $ \(name,n,e) -> do
    m <- load name
    withVM m $ \vm -> forM_ [reference,vm] $ \fn -> do
      graph <- ok (explore (Engine m fn defaults))
      assert (name ++ " graph") (IM.size graph == n && sum (map (length . outgoing) (IM.elems graph)) == (e :: Int))
  dining <- load "dining"
  graph <- ok (explore (engine dining))
  assert "dining deadlock" (["has1 has1 taken taken table"] ==
    [render (termAt v) | v <- IM.elems graph, null (outgoing v)])
  gcd' <- load "gcd"
  withVM gcd' $ \vm -> forM_ [reference,vm] $ \fn ->
    assert "gcd" . (==["6"]) =<< ok (simulate (Engine gcd' fn defaults) Nothing)

-- Default budgets cover the largest numeral: parts bound to variables are
-- already normal and are not walked again after each equation.
budgets :: IO ()
budgets = do
  big <- inline "init = 4096 - 4000. X - z = X. s(X) - s(Y) = X - Y. z - s(Y) = z."
  withVM big $ \vm -> forM_ [reference,vm] $ \fn -> do
    t <- ok (initialState (Engine big fn defaults))
    assert "large subtraction" (render t == "96")
  -- A left side that is a bare variable binds the redex itself.
  loop <- inline "init = a. X = X."
  reject "bare variable equation" limited (initialState (Engine loop reference defaults {reductions=8}))
  -- Exponential variable duplication is charged against the work budget.
  blowup <- inline "init = dup 30 a. dup z X = X. dup s(N) X = dup N (pair X X)."
  reject "exponential duplication work limit" limited (initialState (Engine blowup reference defaults))
  -- Spot helper is terminated cleanly when a timeout fires.
  tmp <- getTemporaryDirectory
  bracket (openTempFile tmp "srs-sleep.sh") (removeFile . fst) $ \(script, h) -> do
    hPutStrLn h "#!/bin/sh"
    hPutStrLn h "sleep 30"
    hClose h
    setPermissions script (setOwnerExecutable True (setOwnerReadable True emptyPermissions))
    prev <- lookupEnv "SRS_SPOT"
    let restore = maybe (unsetEnv "SRS_SPOT") (setEnv "SRS_SPOT") prev
    bracket (setEnv "SRS_SPOT" script) (const restore) $ \() -> do
      m <- inline "init = a. a ok = true. check always ok."
      let eng = engine m
      g <- ok (explore eng)
      res <- timeout 100000 (runExceptT (checkProperty eng g (snd (head (properties m)))))
      assert "spot helper terminates on timeout" (res == Nothing)

-- A step and an observation cost what the rule writes, not what the state
-- holds. This state has 12,000 nodes and the budget is 40, so walking it
-- again after a transition, as the engine once did, stops here. A rule that
-- copies the state still pays for the copy: otherwise doubling it at every
-- step would build an exponential term for almost nothing.
sparse :: IO ()
sparse = do
  m <- inline $ unlines
    [ "init = [" ++ unwords (replicate 3000 "(idle z)") ++ "] 3 go."
    , "(E::Es) s(N) go --> ((busy N)::Es) (N next) go. [tick]"
    , "(E::Es) z go --> (Es Es) z go. [copy]"
    , "N next = N."
    , "Es N go ready = N none."
    , "z none = true."
    , "s(N) none = false." ]
  withVM m $ \vm -> forM_ [("ref",reference),("vm",vm)] $ \(name,fn) -> do
    let eng = Engine m fn defaults
        tight = eng {limits=defaults {work=40}}
    t <- ok (initialState eng)
    edges <- ok (successors tight t)
    assert (name ++ " sparse step") (map (label . fst) edges == ["tick"] &&
      take 21 (concatMap (render . snd) edges) == "[(busy 2) (idle 0) (i")
    assert (name ++ " sparse observation") . not =<< ok (observe tight t "ready")
    let empty = case t of { Node "$seq" [es,_,go] -> Node "$seq" [es,atom "z",go]; other -> other }
    reject (name ++ " copied state") limited (successors tight empty)
    assert (name ++ " copy within budget") . (==1) . length =<< ok (successors eng empty)

-- The reference matcher is the faster one, so it is what a command uses
-- unless told otherwise.
engineChoice :: IO ()
engineChoice = forM_ ["run","trace","replay","check"] $ \cmd -> do
  let chosen flags = either (const Nothing) (Just . useVM) (options cmd flags)
  assert (cmd ++ " engine") (map chosen [[],["--engine","ref"],["--engine","vm"],["--engine","jit"]]
    == [Just False,Just False,Just True,Nothing])

-- The shape index may only skip rules that cannot match.
index :: IO ()
index = do
  m <- inline $ unlines
    [ "init = a.", "wrap X = X.", "X Y choose = X.", "(A::B) Y choose = A.", "s(X) = X."
    , "pair X X = X.", "[] = z.", "X = X." ]
  forM_ [0..511] $ \i -> forM_ (equations m) $ \r -> do
    let t = fst (tree 4 i)
    hit <- reference r t
    assert ("index case " ++ show i) (plausible r t || hit == Nothing)

main :: IO ()
main = do
  frontend
  examples
  budgets
  sparse
  engineChoice
  index
  shop <- load "shop"
  retry <- load "retry"
  forM_ [shop,retry] $ \m -> withVM m $ \vm -> do
    let eng = Engine m vm defaults
    graph <- ok (explore eng)
    assert "checkout states" (map (render . termAt) (IM.elems graph) ==
      ["[(apple 3) (milk 5)] 20 purchase","[(milk 5)] 17 purchase","[] 12 purchase","12 done"])
    assert "deterministic checkout" . (==["12 done"]) =<< ok (simulate eng Nothing)
    forM_ [("[] 20 purchase","20 done"),("[(apple 3)] 2 purchase","0 done")] $ \(src,expected) -> do
      t <- start <$> inline ("init = " ++ src ++ ".")
      result <- ok (simulate (eng {model=m {start=t}}) Nothing)
      assert src (result == [expected])
    reject "missing predicate" invalid (observe eng (start m) "unknown")
    reject "state limit" limited (explore (eng {limits=defaults {states=1}}))
    reject "work limit" limited (initialState (eng {limits=defaults {work=1}}))
    let short = eng {limits=defaults {steps=1}}
    reject "run truncated" limited (simulate short Nothing)
    sampleRows <- ok (simulate short (Just 7))
    assert "bounded trace" (last sampleRows=="sample limit")
    ok (replayTrace (engine m) (unlines sampleRows))
  let eng = engine retry
  rows <- ok (simulate eng (Just 7))
  assert "retry sampled" ("[retry]" `isInfixOf` unlines rows && last rows=="terminal")
  withVM retry $ \vm -> ok (replayTrace (eng {apply=vm}) (unlines rows))
  reject "tampering" invalid (replayTrace eng (unlines (init rows ++ ["sample limit"])))
  reject "different model" invalid (replayTrace (engine shop) (unlines rows))
  graph <- ok (explore eng)
  let f = snd (head (properties retry))
  _ <- ok (replay eng graph f (Lasso [] [0]))
  forM_ [Lasso [0] [],Lasso [1] [1],Lasso [0] [99],Lasso [0] [2],
         Lasso [] [0,1],Lasso [0,1,2] [3]] $ \bad ->
    reject (show bad) limited (replay eng graph f bad)
  forM_ ["","verified garbage","violated 0 0","violated 1 2 0 1","violated 0 1 18446744073709551616"] $ \s ->
    assert ("Spot protocol " ++ s) (isLeft (parseReply s))
  forM_ [("a = a.",limited),("a = b. a = b.",invalid)] $ \(src,expected) -> do
    m <- inline ("init = a. " ++ src)
    withVM m $ \vm -> forM_ [reference,vm] $ \fn ->
      reject src expected (initialState (Engine m fn defaults {reductions=4}))
  parity
