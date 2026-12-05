import FPRISC (Core(..))
import Workers
import Core.Opt.ProductParameters (emptyProductParameters, withCheckedKinds)
import Compiler.DataLayout (Kind(..))
import qualified Data.Map.Strict as M
import Control.Monad (unless)
app n = foldl CApp (CVar n)
check n p = unless p (error n)
-- Scalar workers take their kinds from checked interfaces only. Hand-built
-- Core has none, so each case states the kinds its source would be checked at.
-- Field workers are made on typed Core: tests/TypedFieldWorkers.hs.
scalarsWith ck p = let (q,_,_) = workerizeWithProducts (withCheckedKinds ck emptyProductParameters) True p in q
ints name ps = (name, ps, (map (const (Just KI)) ps, Just KI))
main = do
  let v=CVar
  let scalar=( ["n","a"],CIf (app "==" [v "n",CInt 0]) (v "a") (app "sum" [app "-" [v "n",CInt 1],app "+" [v "a",v "n"]]))
      sums=M.fromList [("sum",scalar)]
  check "recursive scalar selected" (M.member "$worker.scalar.sum" (scalarsWith [ints "sum" ["n","a"]] sums))
  let vectors=M.insert "main" ([],app "Vec.map" [v "sum",v "vector"]) sums
  check "vector callback retains kernel view" (scalarsWith [ints "sum" ["n","a"]] vectors==vectors)
  let unknown=M.fromList [("eq",(["n","a","b"],CIf (app "==" [v "n",CInt 0]) (app "==" [v "a",v "b"]) (app "eq" [app "-" [v "n",CInt 1],v "a",v "b"])))]
  check "polymorphic equality declines" (scalarsWith [("eq",["n","a","b"],([Just KI,Nothing,Nothing],Just KB))] unknown==unknown)
  let helper=M.fromList [("sum",(["n","a"],app "+" [v "n",v "a"]))]
  check "one-off helper declines" (scalarsWith [ints "sum" ["n","a"]] helper==helper)
  let many=M.fromList [("f"++show n,(["x"],CIf (app "==" [v "x",CInt 0]) (CInt 0) (app ("f"++show n) [app "-" [v "x",CInt 1]]))) | n<-[1..300]]
  check "one private scalar worker per eligible loop beyond the former count limit"
    (M.size (scalarsWith [ints n ["x"] | n<-M.keys many] many)==2*M.size many)
  let scalarArity width = let ps="n":["a"++show i | i<-[1..width-1::Int]]
                              sumArgs=foldr (\x rest -> app "+" [v x,rest]) (CInt 0) (tail ps)
                              body=CIf (app "==" [v "n",CInt 0]) sumArgs
                                (app "wideScalar" (app "-" [v "n",CInt 1]:map v (tail ps)))
                          in M.singleton "wideScalar" (ps,body)
  mapM_ (\width -> check "native arity controls raw scalar worker admission"
    (M.member "$worker.scalar.wideScalar" (let p=scalarArity width in scalarsWith [ints "wideScalar" (fst (p M.! "wideScalar"))] p) == (width<=64))) [8,9,64,65]
  let longScalar=foldr (\i b->CLet ("v"++show i) (app "+" [v "n",CInt i]) b)
        (snd scalar) [1..300]
      longProg=M.singleton "sum" (["n","a"],longScalar)
      collision=M.insert "$worker.scalar.sum" (["n"],v "n") sums
      capture=M.singleton "sum" (["n","a"],CLet "$worker.scalar.sum" (CInt 0) (snd scalar))
  check "large recursive scalar body is admitted" (M.member "$worker.scalar.sum" (scalarsWith [ints "sum" ["n","a"]] longProg))
  check "existing scalar worker name cannot alias a new clone" (scalarsWith [ints "sum" ["n","a"]] collision==collision)
  check "private scalar callee cannot be captured by a lexical binding" (scalarsWith [ints "sum" ["n","a"]] capture==capture)
  let generic=M.fromList [("identity",(["x"],v "x")),("plusOne",(["n"],app "+" [v "n",CInt 1])),
        ("again",(["n"],CIf (app "==" [v "n",CInt 0]) (app "plusOne" [v "n"])
          (app "again" [app "identity" [app "-" [v "n",CInt 1]]])))]
  check "a caller cannot pin an unconstrained callee or leave an orphan twin"
    (scalarsWith [("identity",["x"],([Nothing],Nothing)),ints "plusOne" ["n"],ints "again" ["n"]] generic==generic)
  let conflict=M.fromList [("a",(["n"],CIf (app "==" [v "n",CInt 0]) (CInt 1) (app "b" [v "n"]))),
        ("b",(["n"],CIf (app "a" [v "n"]) (CInt 1) (CInt 0)))]
  -- such a component cannot be checked at raw kinds, so it has none
  check "a component with no checked kinds is left alone"
    (scalarsWith [] conflict==conflict)
  putStrLn "Workers Core: scalar admission, unknown kinds, vector tier and clone budget PASS"

