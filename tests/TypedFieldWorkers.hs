-- Field workers on typed Core (Core.Typed.FieldWorkers): what gets a worker,
-- what is declined, and that every result is checked closed code.
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.FieldWorkers
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Control.Monad (unless)
import Control.Monad.State.Strict

check name ok=unless ok (error name)
right=either error id
int=TC "Int"
bool=TC "Bool"
pair=TTupT [int,int]
rec=TRec (RExt "acc" int (RExt "n" int RNil))
list=TAp (TC "List") int
b n ty=Binder (BinderId (Namespace "fields-test") n) ("v"++show n) (Forall [] [] ty) (linShapeT [] ty)
e ty node=Expr ty (linShapeT [] ty) Generated Nothing node
ref x=e (binderType x) (Var (Local (binderId x)))
bindP x=Pattern (binderType x) "p" (Bind x)
tuple xs=e (TTupT (map exprType xs)) (TupleValue xs)
invoke result name args=foldl (\f a->case exprType f of TFn _ ty->e ty (Apply f a);_->error "test arrow") start args
  where ty=foldr (TFn . exprType) result args
        start=e ty (Var (Global name (Forall [] [] ty)))
constructors=M.fromList [("Nil",Forall [0] [] (TAp (TC "List") (TV 0))),
  ("Cons",Forall [0] [] (TFn (TV 0) (TFn (TAp (TC "List") (TV 0)) (TAp (TC "List") (TV 0)))))]
types=TypeContext [] constructors
space=Namespace "pass"
close fn=right (evalState (closeFunction space freshName types fn) 0)
  where freshName _=do n<-get;put (n+1);pure ("closed"++show (n::Int))
none=right (codeLibrary [])
sole=soleConstructors types
run supplied f=right (fieldWorkersClosed space types sole S.empty M.empty none supplied f)
mentions text f=text `isInfixOf` show (functionBody (closedRoot f))
workers f=[c | (CodeId name,c)<-M.toList (closedCode f),"$worker.fields." `isInfixOf` name]
builds c=or [True | x<-universe (codeBody c),TupleValue _<-[exprNode x]]
universe x=x:concatMap universe (children x)
children x=case exprNode x of
  Let _ a z->[a,z]
  LetPattern _ a z->[a,z]
  If c a z->[c,a,z]
  Sequence a z->[a,z]
  Apply f a->[f,a]
  TupleValue xs->xs
  RecordValue fs->map snd fs
  CodeCall _ _ xs->xs
  MatchTail _ as alts z->as++[arm | Alternative _ _ arm<-alts]++[z]
  Note a->[a]
  _->[]

main=do
  -- step (a, b) flag = if flag then a else step (b, a) flag
  let p=b 0 pair;flag=b 1 bool;a=b 2 int;c=b 3 int
      loop name result leaf=Function name [p,flag] (e result (LetPattern (Pattern pair "p" (TuplePattern [bindP a,bindP c])) (ref p)
        (e result (If (ref flag) leaf (invoke result name [tuple [ref c,ref a],ref flag])))))
      stepFn=close (loop "step" int (ref a))
      (stepAfter,stepMade,stepForwards)=run M.empty stepFn
  check "a tuple rebuilt at every recursive call gets a worker" (stepMade==1 && length (workers stepAfter)==1
    && mentions "$worker.fields.step" stepAfter && verifyClosed types stepAfter==Right ())
  check "the worker takes the fields and builds no tuple" (case workers stepAfter of
    [w]->length (codeParameters w)==3 && not (builds w)
    _->False)
  check "a worker of a function without captures is published" (map fst stepForwards==[DefinitionCallee "step"])
  check "a second run finds the worker already there" (let (_,again,_)=run M.empty stepAfter in again==0)

  -- swap (a, b) flag = if flag then (a, b) as given else swap (b, a) flag
  let swapFn=close (loop "swap" pair (ref p))
      (swapAfter,swapMade,_)=run M.empty swapFn
  check "a parameter returned as it is is rebuilt once at the exit" (swapMade==1 && verifyClosed types swapAfter==Right ()
    && all builds (workers swapAfter))

  -- leak hands the whole tuple to code this pass knows nothing about
  let leakFn=close ((loop "leak" int (ref a)) {functionBody=e int (Sequence (invoke int "observe" [ref p]) (functionBody (loop "leak" int (ref a))))})
      (leakAfter,leakMade,_)=run M.empty leakFn
  check "a parameter that escapes whole keeps the function as it is" (leakMade==0 && null (workers leakAfter))

  -- bump s flag = if flag then s else bump { s | n = s.acc } flag
  let s=b 10 rec;rflag=b 11 bool
      update base=e rec (PlannedUpdate base (UpdatePlan ["n"] [UpdateBranch 0
        [("acc",KeepField),("n",ReplaceField (e int (RecordField base ["acc"])))]]))
      bumpFn=close (Function "bump" [s,rflag] (e rec (If (ref rflag) (ref s) (invoke rec "bump" [update (ref s),ref rflag]))))
      (bumpAfter,bumpMade,_)=run M.empty bumpFn
  check "a record updated at every recursive call gets a worker" (bumpMade==1 && verifyClosed types bumpAfter==Right ()
    && (case workers bumpAfter of [w]->length (codeParameters w)==3;_->False))

  -- tally {acc, n} flag = if flag then acc else tally {n = n + 1, acc = acc + n} flag
  -- The fields are written out of name order. Arithmetic over locals may be
  -- evaluated in either order; a call may not.
  let t=b 12 rec;tflag=b 13 bool;ta=b 14 int;tn=b 15 int
      plus x y=invoke int "+" [x,y]
      tallyWith name values=close (Function name [t,tflag] (e int (LetPattern (Pattern rec "p" (RecordPattern [("acc",ta),("n",tn)])) (ref t)
        (e int (If (ref tflag) (ref ta) (invoke int name [e rec (RecordValue values),ref tflag]))))))
      (tallyAfter,tallyMade,_)=run M.empty (tallyWith "tally" [("n",plus (ref tn) (e int (IntValue 1))),("acc",plus (ref ta) (ref tn))])
      (_,orderedMade,_)=run M.empty (tallyWith "ordered" [("n",invoke int "observe" [ref tn]),("acc",invoke int "observe" [ref ta])])
  check "a record written out of name order with plain arithmetic gets a worker" (tallyMade==1 && verifyClosed types tallyAfter==Right ())
  check "a record written out of name order with calls keeps its order" (orderedMade==0)

  -- A helper in the middle argument must run once, after the first
  -- observation and before the last, even after the product is split.
  let observe name=invoke int name [ref ta]
      next=invoke rec "next" [observe "beforeNext"]
      ordered=close (Function "turn" [ta,t,tn] (e int (If (e bool (BoolValue False))
        (e int (RecordField (ref t) ["acc"]))
        (invoke int "turn" [observe "firstArg",next,observe "lastArg"]))))
      suppliedTurn=M.singleton (DefinitionCallee "turn",1) [(3,Product (RecordShape ["acc","n"]) 2)]
      (turnAfter,turnCount,_)=run suppliedTurn ordered
      order=[n | w<-workers turnAfter,x<-universe (codeBody w),Var (Global n _)<-[exprNode x]]
  check "helper split keeps ordered arguments exactly once"
    (turnCount==1 && verifyClosed types turnAfter==Right () && order==["firstArg","next","beforeNext","lastArg"])

  -- first q = let (x, y) = q in x; called as first (z, z) from another definition
  let q=b 20 pair;x=b 21 int;y=b 22 int;z=b 23 int;m=b 24 pair
      firstFn=close (Function "first" [q] (e int (LetPattern (Pattern pair "p" (TuplePattern [bindP x,bindP y])) (ref q) (ref x))))
      makeFn=close (Function "make" [z] (invoke int "first" [tuple [ref z,ref z]]))
      middleFn=close (Function "middle" [m] (invoke int "first" [ref m]))
      supplied=suppliedClosed types makeFn
      (firstAlone,aloneMade,_)=run M.empty firstFn
      (firstAfter,firstMade,forwards)=run supplied firstFn
  check "a function that is not recursive needs a caller that builds the product" (aloneMade==0 && null (workers firstAlone))
  check "a product built at a call elsewhere is a reason for a worker" (M.member (DefinitionCallee "first",0) supplied
    && firstMade==1 && verifyClosed types firstAfter==Right ())
  let library=right (codeLibrary [firstAfter])
      (makeAfter,moved)=right (redirectClosed types (M.fromList forwards) library makeFn)
  check "the call that builds the product reaches the worker with the fields" (moved && mentions "$worker.fields.first" makeAfter
    && not (mentions "TupleValue" makeAfter) && verifyClosed types makeAfter==Right ())
  check "a call that passes a whole value keeps calling the function" (let (after,changed)=right (redirectClosed types (M.fromList forwards) library middleFn)
    in not changed && not (mentions "$worker.fields." after))
  check "a parameter passed on as it is carries its shape to the callee"
    (passedClosed middleFn==[((DefinitionCallee "middle",0,1),(DefinitionCallee "first",0,1))])

  -- a function named inside a vector operation is read by the vector planner as written
  let v=b 30 list
      mapper=close (Function "mapper" [v] (invoke list "Vector.Lin.map" [e (TFn pair int) (Var (Global "first" (Forall [] [] (TFn pair int)))),ref v]))
  check "vector callbacks are blocked" (DefinitionCallee "first" `S.member` blockedCallees [firstFn,mapper])
  let (blockedAfter,blockedMade,_)=right (fieldWorkersClosed space types sole (blockedCallees [firstFn,mapper]) M.empty none supplied firstFn)
  check "a blocked function gets no worker" (blockedMade==0 && null (workers blockedAfter))
  putStrLn "typed field worker shape, decline, update, redirect and block checks PASS"
