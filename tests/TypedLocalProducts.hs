-- Local products on typed Core (Core.Typed.LocalProducts): which tuples
-- built only to be taken apart lose their cells, and which keep them.
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.LocalProducts
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import qualified Data.Map.Strict as M
import Control.Monad (unless)
import Control.Monad.State.Strict
import Data.Functor.Const (Const(..))
import Core.Typed.Walk (mapChildrenM)

check name ok=unless ok (error name)
right=either error id
int=TC "Int"
bool=TC "Bool"
pair=TTupT [int,int]
b n ty=Binder (BinderId (Namespace "locals-test") n) ("v"++show n) (Forall [] [] ty) (linShapeT [] ty)
e ty node=Expr ty (linShapeT [] ty) Generated Nothing node
ref x=e (binderType x) (Var (Local (binderId x)))
tuple xs=e (TTupT (map exprType xs)) (TupleValue xs)
bindP x=Pattern (binderType x) "p" (Bind x)
pairP x y=Pattern pair "p" (TuplePattern [bindP x,bindP y])
invoke result name args=foldl (\f a->case exprType f of TFn _ ty->e ty (Apply f a);_->error "test arrow") start args
  where ty=foldr (TFn . exprType) result args
        start=e ty (Var (Global name (Forall [] [] ty)))
plus x y=invoke int "+" [x,y]
letIn x rhs body=e (exprType body) (Let x rhs body)
types=TypeContext [] (M.fromList [("True",Forall [] [] bool),("False",Forall [] [] bool),("Box",Forall [] [] (TFn int (TFn int box)))])
box=TC "Box"
space=Namespace "pass"
close fn=right (evalState (closeFunction space freshName types fn) 0)
  where freshName _=do n<-get;put (n+1);pure ("closed"++show (n::Int))
nodes x=x:concatMap nodes (getConst (mapChildrenM (\c->Const [c]) x))
tuples f=length [() | x<-nodes (functionBody (closedRoot f)),TupleValue _<-[exprNode x]]
run copied fn=right (localProductsClosed space types copied (close fn))

main=do
  let a=b 0 int;c=b 1 int;x=b 2 pair;q=b 3 int;r=b 4 int
  -- split a c = let x = (a, c) in let (q, r) = x in q + r
  let split=Function "split" [a,c] (letIn x (tuple [ref a,ref c]) (e int (LetPattern (pairP q r) (ref x) (plus (ref q) (ref r)))))
      (splitOut,changed1)=run (const False) split
  check "a local only taken apart gets a local per field" (changed1 && tuples splitOut==0)

  -- whole a c = let x = (a, c) in keep x
  let whole=Function "whole" [a,c] (letIn x (tuple [ref a,ref c]) (invoke int "keep" [ref x]))
      (wholeOut,changed2)=run (const True) whole
  check "a local used whole keeps its product" (not changed2 && tuples wholeOut==1)

  -- scrutinee a c = case (a, c) of (q, r) -> q + r
  let scrutinee=Function "scrutinee" [a,c] (e int (Match CaseMatch [tuple [ref a,ref c]] [Alternative [pairP q r] [] (plus (ref q) (ref r))]))
      (scrutineeOut,changed3)=run (const False) scrutinee
  check "a case over a tuple written in place matches its fields" (changed3 && tuples scrutineeOut==0)

  -- inlined a c = let p = (a + 1, c) in <clauses of f z (q, r)> applied to [a, p]:
  -- the inliner's form of a call whose parameter is a tuple pattern
  let z=b 5 int;p=b 6 pair
      clause=Alternative [bindP z,pairP q r] [] (plus (ref z) (plus (ref q) (ref r)))
      inlined=Function "inlined" [a,c] (letIn p (tuple [plus (ref a) (e int (IntValue 1)),ref c])
        (e int (MatchTail (FunctionMatch "f") [ref a,ref p] [clause] (e int (Fail "f: no clause")))))
      (inlinedOut,changed4)=run (const False) inlined
  check "a tuple read as one of several scrutinees is taken apart" (changed4 && tuples inlinedOut==0)

  -- tested a c = let (q, r) = (let t = test a in if t then (a, 0) else (0, c)) in q + r
  let t=b 7 bool
      arm k=Alternative [Pattern bool k (ConstructorPattern k [])] []
      branches=letIn t (invoke bool "test" [ref a])
        (e pair (MatchTail CaseMatch [ref t] [arm "True" (tuple [ref a,e int (IntValue 0)]),arm "False" (tuple [e int (IntValue 0),ref c])]
          (e pair (Fail "case: no matching pattern"))))
      tested=Function "tested" [a,c] (e int (LetPattern (pairP q r) branches (plus (ref q) (ref r))))
      (testedOut,changed5)=run (const True) tested
      calls f=length [() | x<-nodes (functionBody (closedRoot f)),Var (Global "test" _)<-[exprNode x]]
  check "a tree after a call in front is copied per field, the call made once" (changed5 && tuples testedOut==0 && calls testedOut==1)
  check "a tree is not copied at a width left to the erased packs" (not (snd (run (const False) tested)))
  -- boxed a c = let s = Box a c in case s of Box q r -> q + r
  let s=b 8 box
      boxed=Function "boxed" [a,c] (letIn s (e box (Construct "Box" [ref a,ref c]))
        (e int (Match CaseMatch [ref s] [Alternative [Pattern box "Box" (ConstructorPattern "Box" [bindP q,bindP r])] [] (plus (ref q) (ref r))])))
      (boxedOut,changed6)=run (const False) boxed
      constructs f=length [() | x<-nodes (functionBody (closedRoot f)),Construct _ _<-[exprNode x]]
  check "a constructor built only to be matched gets a local per field" (changed6 && constructs boxedOut==0)

  -- updated a c = let w = { a = a, c = c } in { w | c = a + 1 }.c
  let rec=TRec (RExt "a" int (RExt "c" int RNil))
      w=b 9 rec
      written=e rec (RecordValue [("a",ref a),("c",ref c)])
      plan=UpdatePlan ["c"] [UpdateBranch 0 [("a",KeepField),("c",ReplaceField (plus (ref a) (e int (IntValue 1))))]]
      update=e rec (PlannedUpdate (ref w) plan)
      updated=Function "updated" [a,c] (letIn w written (e int (RecordField update ["c"])))
      (updatedOut,changed7)=run (const False) updated
      records f=length [() | x<-nodes (functionBody (closedRoot f)),RecordValue _<-[exprNode x]]
      updates f=length [() | x<-nodes (functionBody (closedRoot f)),PlannedUpdate _ _<-[exprNode x]]
  check "an update of a record taken apart is a record of its fields" (changed7 && updates updatedOut==0 && records updatedOut==1)
  -- direct a c = { { a = a, c = c } | c = a + 1 }
  let direct=Function "direct" [a,c] (e rec (PlannedUpdate written plan))
      (directOut,changed8)=run (const False) direct
  check "an update of a record written in place builds one record" (changed8 && updates directOut==0 && records directOut==1)
  putStrLn "typed local products: ok"
