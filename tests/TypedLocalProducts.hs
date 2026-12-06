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
import Core.Typed.Erase (Layout(..),eraseFunctionWith)
import Core.Typed.Verify (verifyFunction)
import Core.Syntax (Core(..))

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

  -- local packs, the last link stage: a tree left to the packs is kept as
  -- it is, marked, and erasure writes its products as $product.pack2
  let pack n=n>=2 && n<=8
      runPacks packed fn=right (localPacksClosed types packed (close fn))
      packs f=length [() | x<-nodes (functionBody (closedRoot f)),LocalPack _<-[exprNode x]]
      layout=Layout (\_->do n<-get;put (n+1);pure ("erase"++show (n::Int)))
        (\n->case n of "Tup2"->Just (4,0,2);"True"->Just (1,1,0);"False"->Just (1,0,0);_->Nothing)
        (M.fromList [(["a","c"],100)]) (\_ _ _->pure ()) (const [])
      erased f=snd (right (evalState (eraseFunctionWith M.empty types layout (closedRoot f)) (0::Int)))
      coreNodes x=x:case x of
        CLet _ y z->coreNodes y++coreNodes z
        CIf c y z->coreNodes c++coreNodes y++coreNodes z
        CApp y z->coreNodes y++coreNodes z
        CMk _ _ fs->concatMap coreNodes fs
        CProj _ y->coreNodes y
        CTagEq _ _ y->coreNodes y
        _->[]
      packsErased f=length [() | CVar "$product.pack2"<-coreNodes (erased f)]
      cellsErased f=length [() | CMk _ _ (_:_)<-coreNodes (erased f)]
      (packedOut,changed9)=runPacks pack tested
      front f=case exprNode (functionBody (closedRoot f)) of
        Let _ x rest | Var (Global "test" _)<-exprNode (fst (spineOf x)),LetPattern _ y _<-exprNode rest,LocalPack _<-exprNode y->True
        _->False
      spineOf x=case exprNode x of Apply g _->spineOf g;_->(x,())
  check "a tree left to the packs is marked where it is" (changed9 && packs packedOut==1 && tuples packedOut==2)
  check "the call in front of the tree is made once, outside" (calls packedOut==1 && front packedOut)
  check "erasure writes the pack's products as its fields" (packsErased packedOut==2 && cellsErased packedOut==0)
  check "no pack at a width not admitted" (not (snd (runPacks (const False) tested)))
  -- swapped a c = let x = (if a < c then (a, c) else (c, a)) in keep x
  let less=invoke bool "<" [ref a,ref c]
      swap=e pair (If less (tuple [ref a,ref c]) (tuple [ref c,ref a]))
      kept=Function "kept" [a,c] (letIn x swap (invoke int "keep" [ref x]))
  check "a tree used whole keeps its cells" (not (snd (runPacks pack kept)))
  -- fields a c = let w = (if a < c then { a = a, c = c } else { a = c, c = a }) in w.a + w.c
  let recTree=e rec (If less (e rec (RecordValue [("a",ref a),("c",ref c)])) (e rec (RecordValue [("a",ref c),("c",ref a)])))
      fieldsFn=Function "fields" [a,c] (letIn w recTree (plus (e int (RecordField (ref w) ["a"])) (e int (RecordField (ref w) ["c"]))))
      (fieldsOut,changed10)=runPacks pack fieldsFn
  check "a record read only by field is packed" (changed10 && packs fieldsOut==1 && packsErased fieldsOut==2 && cellsErased fieldsOut==0)
  -- joined a c m = let (q, r) = (case m of (True, True) -> (a, c) | _ -> (c, a)) in q + r:
  -- erasure gives the first arm (three tests) a join for the second
  let pairB=TTupT [bool,bool]
      m=b 10 pairB
      truly=Pattern bool "True" (ConstructorPattern "True" [])
      both=Pattern pairB "p" (TuplePattern [truly,truly])
      choice=e pair (Match CaseMatch [ref m] [Alternative [both] [] (tuple [ref a,ref c]),Alternative [Pattern pairB "_" Wildcard] [] (tuple [ref c,ref a])])
      joined=Function "joined" [a,c,m] (e int (LetPattern (pairP q r) choice (plus (ref q) (ref r))))
  check "a case with an arm erasure joins keeps its cells" (not (snd (runPacks pack joined)))
  -- unread a c = let (_, _) = (if a < c then (a, c) else (c, a)) in a
  let blank=Pattern pair "p" (TuplePattern [Pattern int "_" Wildcard,Pattern int "_" Wildcard])
      unread=Function "unread" [a,c] (e int (LetPattern blank swap (ref a)))
  check "a local none of whose fields is read is not packed" (not (snd (runPacks pack unread)))
  -- fronted a c = let (q, r) = (let (g1, g2) = split a c in (g2, g1)) in q + r:
  -- the pattern binding in front runs once, outside the pack or the copies
  let g1=b 11 int;g2=b 12 int
      split2=e pair (LetPattern (pairP g1 g2) (invoke pair "split" [ref a,ref c]) (tuple [ref g2,ref g1]))
      fronted=Function "fronted" [a,c] (e int (LetPattern (pairP q r) split2 (plus (ref q) (ref r))))
      (frontedOut,changed11)=runPacks pack fronted
      hoisted f=case exprNode (functionBody (closedRoot f)) of
        LetPattern _ x rest | Var (Global "split" _)<-exprNode (fst (spineOf x)),LetPattern _ y _<-exprNode rest,LocalPack _<-exprNode y->True
        _->False
      (copiedOut,changed12)=run (const True) fronted
  check "a pattern binding in front of a pack is made once, outside" (changed11 && packs frontedOut==1 && hoisted frontedOut)
  check "a tree after a pattern binding in front is copied per field" (changed12 && tuples copiedOut==0)
  -- bumped o a = let v = { o | c = a + 1 } in v.a + v.c, o : { a : Int, c : Int | p }:
  -- an update planned over one layout, read only by field
  let open=TRec (RExt "a" int (RExt "c" int (RV 0)))
      o=b 13 open
      v=b 14 open
      raised=ReplaceField (plus (ref a) (e int (IntValue 1)))
      readBoth=plus (e int (RecordField (ref v) ["a"])) (e int (RecordField (ref v) ["c"]))
      one=UpdatePlan ["c"] [UpdateBranch 100 [("a",KeepField),("c",raised)]]
      bumped=Function "bumped" [o,a] (letIn v (e open (PlannedUpdate (ref o) one)) readBoth)
      (bumpedOut,changed13)=runPacks pack bumped
  check "an update over one layout read only by field is packed" (changed13 && packs bumpedOut==1 && packsErased bumpedOut==1 && cellsErased bumpedOut==0)
  check "no update is copied per field" (not (snd (run (const True) bumped)))
  -- the same update planned over two layouts: a field's place differs
  let two=UpdatePlan ["c"] [UpdateBranch 100 [("a",KeepField),("c",raised)],UpdateBranch 101 [("a",KeepField),("b",KeepField),("c",raised)]]
      twice=Function "twice" [o,a] (letIn v (e open (PlannedUpdate (ref o) two)) readBoth)
  check "an update over two layouts keeps its cells" (not (snd (runPacks pack twice)))
  -- evaluated a c = (if a < c then (a, c) else (c, a)); a: a value only
  -- evaluated, as a field a pattern binding leaves out is
  let evaluated=Function "evaluated" [a,c] (e int (Sequence swap (ref a)))
      (evaluatedOut,changed14)=runPacks pack evaluated
  check "a tree only evaluated is packed" (changed14 && packs evaluatedOut==1 && packsErased evaluatedOut==2 && cellsErased evaluatedOut==0)
  check "no pack of a tree only evaluated at a width not admitted" (not (snd (runPacks (const False) evaluated)))
  -- the verifier (every rewrite above passed it) refuses a pack the stage
  -- would not make
  let verified fn=verifyFunction types fn==Right ()
      packed ty x=e ty (LocalPack x)
      byField=e int (LetPattern (pairP q r) (ref x) (plus (ref q) (ref r)))
  check "the verifier accepts a pack a let binds" (verified (Function "bound" [a,c] (letIn x (packed pair swap) byField)))
  check "the functions below verify without their packs" (all verified [Function "call" [a,c] (letIn x (invoke pair "split" [ref a,ref c]) byField),twice,joined])
  check "the verifier refuses a pack outside a binding" (not (verified (Function "loose" [a,c] (packed pair swap))))
  check "the verifier refuses a pack of a call" (not (verified (Function "call" [a,c] (letIn x (packed pair (invoke pair "split" [ref a,ref c])) byField))))
  check "the verifier refuses a pack of an update over two layouts" (not (verified (Function "twice" [o,a] (letIn v (packed open (e open (PlannedUpdate (ref o) two))) readBoth))))
  check "the verifier refuses a pack with an arm erasure joins" (not (verified (Function "joined" [a,c,m] (e int (LetPattern (pairP q r) (packed pair choice) (plus (ref q) (ref r)))))))
  putStrLn "typed local products: ok"
