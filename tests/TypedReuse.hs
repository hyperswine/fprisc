-- Constructor reuse on typed Core (Core.Typed.Reuse): which products are
-- built over the cell of a local, and what keeps a cell from being reused.
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Reuse
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Control.Monad (unless)
import Control.Monad.State.Strict
import Data.Functor.Const (Const(..))
import Core.Typed.Walk (mapChildrenM)

check name ok=unless ok (error name)
right=either error id
int=TC "Int"
bool=TC "Bool"
pair=TTupT [int,int]
triple=TTupT [int,int,int]
b n ty=Binder (BinderId (Namespace "reuse-test") n) ("v"++show n) (Forall [] [] ty) (linShapeT [] ty)
e ty node=Expr ty (linShapeT [] ty) Generated Nothing node
ref x=e (binderType x) (Var (Local (binderId x)))
tuple xs=e (TTupT (map exprType xs)) (TupleValue xs)
bindP x=Pattern (binderType x) "p" (Bind x)
invoke result name args=foldl (\f a->case exprType f of TFn _ ty->e ty (Apply f a);_->error "test arrow") start args
  where ty=foldr (TFn . exprType) result args
        start=e ty (Var (Global name (Forall [] [] ty)))
letIn x rhs body=e (exprType body) (Let x rhs body)
first x=e int (LetPattern (Pattern pair "p" (TuplePattern [bindP (b 900 int),Pattern int "_" Wildcard])) (ref x) (ref (b 900 int)))
field n k x=e int (LetPattern (Pattern pair "p" (TuplePattern [if k==(0::Int) then bindP (b n int) else Pattern int "_" Wildcard,
  if k==1 then bindP (b n int) else Pattern int "_" Wildcard])) (ref x) (ref (b n int)))
types=TypeContext [] M.empty
space=Namespace "pass"
close fn=right (evalState (closeFunction space freshName types fn) 0)
  where freshName _=do n<-get;put (n+1);pure ("closed"++show (n::Int))
nodes x=x:concatMap nodes (getConst (mapChildrenM (\c->Const [c]) x))
roots f=[r | x<-nodes (functionBody (closedRoot f)),ReuseCell r _<-[exprNode x]]
run resetting fn=right (reuseClosed space types (const False) (S.fromList resetting) M.empty (close fn))

main=do
  let a=b 0 int;x=b 1 pair
  -- bump a = let x = (a, a) in (x.0 + 1, x.1)
  let bump=Function "bump" [a] (letIn x (tuple [ref a,ref a]) (tuple [invoke int "+" [field 10 0 x,e int (IntValue 1)],field 11 1 x]))
      (bumped,n1)=run [] bump
  check "a product built from the fields of a fresh local is written over its cell" (n1==1 && roots bumped==[binderId x])

  -- passed a = let x = (a, a) in (keep x, x.1)
  let passed=Function "passed" [a] (letIn x (tuple [ref a,ref a]) (tuple [invoke int "keep" [ref x],field 12 1 x]))
  check "a local passed to a call keeps its cell" (snd (run [] passed)==0)

  -- reset a = let x = (a, a) in (tidy a, x.1)
  let reset=Function "reset" [a] (letIn x (tuple [ref a,ref a]) (tuple [invoke int "tidy" [ref a],field 13 1 x]))
  check "a call that may reset the pool keeps the cell" (snd (run ["tidy"] reset)==0 && snd (run [] reset)==1)

  -- region a = let x = (a, a) in (region (pure a), x.1)
  let region=Function "region" [a] (letIn x (tuple [ref a,ref a]) (tuple [e int (CallRegion (invoke int "pure" [ref a])),field 14 1 x]))
  check "a call region keeps the cell" (snd (run [] region)==0)

  -- shape a = let x = (a, a) in (x.0, x.1, a)
  let shape=Function "shape" [a] (letIn x (tuple [ref a,ref a]) (e triple (TupleValue [field 15 0 x,field 16 1 x,ref a])))
  check "a product of another shape is built in a new cell" (snd (run [] shape)==0)

  -- borrowed p = (p.0 + 1, p.1): a parameter's cell is the caller's
  let p=b 2 pair
      borrowed=Function "borrowed" [p] (tuple [invoke int "+" [field 17 0 p,e int (IntValue 1)],field 18 1 p])
  check "a parameter's cell is never reused" (snd (run [] borrowed)==0)

  -- chain a = let x = (a, a) in let y = (x.1, x.0) in (y.1, y.0)
  let y=b 3 pair
      chain=Function "chain" [a] (letIn x (tuple [ref a,ref a]) (letIn y (tuple [field 19 1 x,field 20 0 x]) (tuple [field 21 1 y,field 22 0 y])))
      (chained,n2)=run [] chain
  -- as the erased pass: a value that only reads the root is not built over it
  check "the last product of a chain is built over the cell before it" (n2==1 && roots chained==[binderId y])

  -- handed a f = let x = (a, a) in let y = (if f then (x.1, a) else x) in (y.1, y.0)
  let handed=Function "handed" [a,b 5 bool] (letIn x (tuple [ref a,ref a])
        (letIn y (e pair (If (ref (b 5 bool)) (tuple [field 26 1 x,ref a]) (ref x))) (tuple [field 27 1 y,field 28 0 y])))
      (handedOn,n3)=run [] handed
  check "a cell handed to the next local is reused again" (n3==2 && S.fromList (roots handedOn)==S.fromList [binderId x,binderId y])

  -- alias a = let x = (a, a) in let z = x in (z.1, a)
  let z=b 4 pair
      alias=Function "alias" [a] (letIn x (tuple [ref a,ref a]) (letIn z (ref x) (tuple [field 23 1 z,ref a])))
  check "a local bound to the root is the root" (snd (run [] alias)==1)

  -- branch a f = let x = (a, a) in if f then (x.1, a) else x
  let f=b 5 bool
      branch=Function "branch" [a,f] (letIn x (tuple [ref a,ref a]) (e pair (If (ref f) (tuple [field 24 1 x,ref a]) (ref x))))
  check "an arm may return the root itself" (snd (run [] branch)==1)

  -- kept a f = let x = (a, a) in if f then (x.1, a) else (first (keep2 x), a)
  let kept=Function "kept" [a,f] (letIn x (tuple [ref a,ref a]) (e pair (If (ref f) (tuple [field 25 1 x,ref a]) (invoke pair "keep2" [ref x]))))
  check "one arm that hands the root on keeps the cell on every arm" (snd (run [] kept)==0)
  -- apart a = let (q, r) = (a, a) in (r, q): the product has no name
  let q=b 6 int;r=b 7 int
      apart=Function "apart" [a] (e pair (LetPattern (Pattern pair "p" (TuplePattern [bindP q,bindP r])) (tuple [ref a,ref a]) (tuple [ref r,ref q])))
      (taken,n4)=run [] apart
  check "a product taken apart where it is built is named and built over" (n4==1 && length (roots taken)==1)
  -- unused a = let (q, r) = (a, a) in q: nothing is built, so no name is made
  let unused=Function "unused" [a] (e int (LetPattern (Pattern pair "p" (TuplePattern [bindP q,bindP r])) (tuple [ref a,ref a]) (ref q)))
  check "no name is made where nothing is built over the cell" (snd (run [] unused)==0)
  -- where the erased optimizer keeps a cheap local pair in registers, it needs no cell
  check "a cheap local product the optimizer scalarizes is not made a root" (snd (right (reuseClosed space types (==2) S.empty M.empty (close bump)))==0)
  -- opened m = let x = { m | a = 1 } in { x | b = 2 }, over an open row
  -- with one layout, where every width is scalarized (no pair returns):
  -- the plan names the product, and an updated local is never scalarized
  let row=TRec (RExt "a" int (RExt "b" int (RV 7)))
      m=b 8 row;o=b 9 row
      plan k v=UpdatePlan [k] [UpdateBranch 5 [(n,if n==k then ReplaceField (e int (IntValue v)) else KeepField) | n<-["a","b"]]]
      opened=Function "opened" [m] (letIn o (e row (PlannedUpdate (ref m) (plan "a" 1))) (e row (PlannedUpdate (ref o) (plan "b" 2))))
      (openedOut,n5)=right (reuseClosed space types (const True) S.empty M.empty (close opened))
  check "an update over an open row with one layout is built over an updated local" (n5==1 && roots openedOut==[binderId o])
  -- step p = (p.1, p.0 + 1); caller a = let x = (a, a) in step x:
  -- step gets a consuming worker, and the caller hands it x's cell
  let sp=b 10 pair
      step=Function "step" [sp] (tuple [field 30 1 sp,invoke int "+" [field 31 0 sp,e int (IntValue 1)]])
      caller=Function "caller" [a] (letIn x (tuple [ref a,ref a]) (invoke pair "step" [ref x]))
      Just (stepName,plan)=planClosed S.empty (close step)
      (stepWorker,made)=right (workerClosed space types S.empty (M.singleton stepName plan) (close step))
      contract=closedOwnedContracts stepWorker M.! planKey plan
      library=right (codeLibrary [stepWorker])
      plans=M.singleton stepName plan {planContract=Just contract}
      (handed,n6)=right (reuseClosed space types (const False) S.empty plans (mergeClosedLibrary library (close caller)))
      calls f=[k | x<-nodes (functionBody (closedRoot f)),CodeCall k _ _<-[exprNode x]]
  check "a definition that rebuilds its parameter gets a consuming worker" (planSlot plan==0 && made==1 && M.member (planKey plan) (closedCode stepWorker))
  check "a fresh local passed to a consuming definition is handed to its worker" (n6==1 && calls handed==[planKey plan])
  -- passed on: caller2 a = let x = (a, a) in (step x, x.0) reads x after the call
  let caller2=Function "caller2" [a] (letIn x (tuple [ref a,ref a]) (e (TTupT [pair,int]) (TupleValue [invoke pair "step" [ref x],field 32 0 x])))
  check "a local read after the call keeps its cell" (snd (right (reuseClosed space types (const False) S.empty plans (mergeClosedLibrary library (close caller2))))==0)
  putStrLn "typed reuse: ok"
