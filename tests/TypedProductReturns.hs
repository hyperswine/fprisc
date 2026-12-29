-- Product returns on typed Core (Core.Typed.ProductReturns): which functions
-- answer in registers (or, for one field, answer the field), which call
-- sites reach the twins, and that every result is checked closed code.
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.FieldWorkers (Callee(..),Product(..),Shape(..),nodes)
import Core.Typed.ProductReturns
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
triple=TTupT [int,int,int]
b n ty=Binder (BinderId (Namespace "returns-test") n) ("v"++show n) (Forall [] [] ty) (linShapeT [] ty)
e ty node=Expr ty (linShapeT [] ty) Generated Nothing node
ref x=e (binderType x) (Var (Local (binderId x)))
bindP x=Pattern (binderType x) "p" (Bind x)
tuple xs=e (TTupT (map exprType xs)) (TupleValue xs)
invoke result name args=foldl (\f a->case exprType f of TFn _ ty->e ty (Apply f a);_->error "test arrow") start args
  where ty=foldr (TFn . exprType) result args
        start=e ty (Var (Global name (Forall [] [] ty)))
types=TypeContext [] M.empty
space=Namespace "pass"
close fn=right (evalState (closeFunction space freshName types fn) 0)
  where freshName _=do n<-get;put (n+1);pure ("closed"++show (n::Int))
none=right (codeLibrary [])
answers fs=M.fromList (concatMap (answersClosed types) fs)
twin known as wanted f=right (twinsClosed space types known as (S.fromList wanted) none f)
code name f=M.lookup (CodeId name) (closedCode f)
names text x=text `isInfixOf` show x
takes q rhs body=e (exprType body) (LetPattern (Pattern pair "p" (TuplePattern (map bindP q))) rhs body)

main=do
  -- A mutually recursive group gets one return convention. A planned
  -- acyclic callee can still supply it; a planned member excludes the cycle.
  let root = DefinitionCallee "root"
      join = CodeCallee (CodeId "join")
      leaf = DefinitionCallee "leaf"
      pairShape = Product TupleShape 2
      graph xs = M.fromList [(root,answer [Call join]),(join,answer (Call root:xs)),
                              (leaf,answer [Make pairShape])]
      answer ls = Answer [int] pair (Just ls)
      choose names = admitted (S.fromList names) 1 8
      good = graph [Call leaf]
      allPairs = M.fromList [(k,pairShape) | k <- [root,join,leaf]]
  check "recursive return group uses a productive external dependency"
    (choose ["leaf"] good == allPairs)
  check "planned lifted member excludes its whole recursive group"
    (choose ["join"] good == M.singleton leaf pairShape)
  check "unproductive, missing and conflicting returns refuse the group"
    (all ((== M.singleton leaf pairShape) . choose [])
      [graph [Trap],graph [Call leaf,Call (DefinitionCallee "absent")],
       graph [Call leaf,Make (Product TupleShape 3)]])
  -- split a b = (a + b, a)
  let a=b 0 int;c=b 1 int
      splitFn=close (Function "split" [a,c] (tuple [invoke int "+" [ref a,ref c],ref a]))
  -- walk a flag = if flag then (a, a) else walk a flag
  let w=b 2 int;flag=b 3 bool
      walkFn=close (Function "walk" [w,flag] (e pair (If (ref flag) (tuple [ref w,ref w]) (invoke pair "walk" [ref w,ref flag]))))
  -- mixed a flag = if flag then (a, a) else unknown a
  let m=b 4 int;mflag=b 5 bool
      mixedFn=close (Function "mixed" [m,mflag] (e pair (If (ref mflag) (tuple [ref m,ref m]) (invoke pair "unknown" [ref m]))))
  -- same p = p
  let p=b 6 pair
      sameFn=close (Function "same" [p] (ref p))
  -- wide a = (a, a, a)
  let t=b 7 int
      wideFn=close (Function "wide" [t] (tuple [ref t,ref t,ref t]))
  -- through a = split a a; around a flag = walk a flag
  let h=b 8 int;hflag=b 9 bool;h2=b 18 int
      throughFn=close (Function "through" [h2] (invoke pair "split" [ref h2,ref h2]))
      aroundFn=close (Function "around" [h,hflag] (invoke pair "walk" [ref h,ref hflag]))
  let functions=[splitFn,walkFn,mixedFn,sameFn,wideFn,throughFn,aroundFn]
      as=answers functions
      known=admitted (S.singleton "walk") 2 8 as
      two=Product TupleShape 2
  check "a function that writes a tuple at its result is admitted" (M.lookup (DefinitionCallee "split") known==Just two)
  check "a loop with a planned region is left out, with what forwards to it" (M.notMember (DefinitionCallee "walk") known
    && M.notMember (DefinitionCallee "around") known)
  let loops=admitted S.empty 2 8 as
  check "a loop without a planned region is admitted, with what forwards to it" (M.lookup (DefinitionCallee "walk") loops==Just two
    && M.lookup (DefinitionCallee "around") loops==Just two)
  check "a result that is a call of an admitted function is that function's product" (M.lookup (DefinitionCallee "through") known==Just two)
  check "a result from a function that is not admitted keeps the function as it is" (M.notMember (DefinitionCallee "mixed") known)
  check "a result that is a value passed in keeps the function as it is" (M.notMember (DefinitionCallee "same") known)
  check "the width bounds are kept" (M.lookup (DefinitionCallee "wide") known==Just (Product TupleShape 3)
    && M.notMember (DefinitionCallee "wide") (admitted S.empty 2 2 as) && M.member (DefinitionCallee "split") (admitted S.empty 2 2 as))

  -- use x = let (q, r) = split x x in q
  let x=b 10 int;q=b 11 int;r=b 12 int
      useFn=close (Function "use" [x] (takes [q,r] (invoke pair "split" [ref x,ref x]) (ref q)))
  check "a pattern binding of a call is a site" (sitesClosed known as useFn==S.singleton (DefinitionCallee "split"))
  let (splitAfter,splitMade)=twin known as [DefinitionCallee "split"] splitFn
  check "the function a site reaches gets a twin" (splitMade==1 && verifyClosed types splitAfter==Right ()
    && maybe False (\c->length (codeParameters c)==2 && null (codeCaptures c)) (code "$worker.ret2.split" splitAfter))
  check "a function no site reaches gets no twin" (snd (twin known as [] splitFn)==0)
  check "a second run finds the twin already there" (snd (twin known as [DefinitionCallee "split"] splitAfter)==0)
  let library=right (codeLibrary [splitAfter])
      (useAfter,moved)=right (redirectReturnsClosed types known as library useFn)
  check "the site calls the twin" (moved && names "$worker.ret2.split" (functionBody (closedRoot useAfter)) && verifyClosed types useAfter==Right ())

  -- a forwarding function's twin calls the callee's twin, once that exists
  let (throughTwinned,throughMade)=twin known as [DefinitionCallee "through"] throughFn
      image=right (codeLibrary [splitAfter,throughTwinned])
      (throughAfter,throughMoved)=right (redirectReturnsClosed types known as image throughTwinned)
  check "a twin's result call waits for the callee's twin" (throughMade==1
    && maybe False (not . names "$worker.ret2.split" . codeBody) (code "$worker.ret2.through" throughTwinned))
  check "a twin's result call goes to the callee's twin" (throughMoved && verifyClosed types throughAfter==Right ()
    && maybe False (names "$worker.ret2.split" . codeBody) (code "$worker.ret2.through" throughAfter))

  -- whole x = let m = split x x in observe m
  let y=b 13 int;whole=b 14 pair
      wholeFn=close (Function "whole" [y] (e int (Let whole (invoke pair "split" [ref y,ref y]) (invoke int "observe" [ref whole]))))
  check "a result kept whole is not a site" (S.null (sitesClosed known as wholeFn)
    && not (snd (right (redirectReturnsClosed types known as library wholeFn))))

  -- late x = let (q, r) = (observe x; split x x) in q
  let z=b 15 int;q2=b 16 int;r2=b 17 int
      call=invoke pair "split" [ref z,ref z]
      lateFn=close (Function "late" [z] (takes [q2,r2] (e pair (Sequence (invoke int "observe" [ref z]) call)) (ref q2)))
      (lateAfter,lateMoved)=right (redirectReturnsClosed types known as library lateFn)
  check "statements in front of the call move in front of the binding" (lateMoved && verifyClosed types lateAfter==Right ()
    && (case exprNode (functionBody (closedRoot lateAfter)) of
          Sequence _ rest | LetPattern _ rhs _<-exprNode rest,CodeCall (CodeId "$worker.ret2.split") [] _<-exprNode rhs->True
          _->False))

  -- a region's exit hands one value out
  let u=b 19 int;q3=b 20 int;r3=b 21 int;v=b 22 int
      region inner=e (exprType inner) (CallRegion inner)
      heldFn=close (Function "held" [u] (takes [q3,r3] (region (invoke pair "split" [ref u,ref u])) (ref q3)))
      overFn=close (Function "over" [v] (region (invoke pair "split" [ref v,ref v])))
      as2=answers (overFn:functions)
      known2=admitted S.empty 2 8 as2
  check "a pattern binding of a call under a region is not a site" (S.null (sitesClosed known as heldFn))
  check "a result through a region exit is the callee's product" (M.lookup (DefinitionCallee "over") known2==Just two)
  let (overTwinned,overMade)=twin known2 as2 [DefinitionCallee "over"] overFn
      image2=right (codeLibrary [splitAfter,overTwinned])
      (overAfter,_)=right (redirectReturnsClosed types known2 as2 image2 overTwinned)
  check "a twin's result under a region stays a call of the function itself" (overMade==1
    && maybe False (\c->not (names "$worker.ret2.split" (codeBody c)) && names "CallRegion" (codeBody c)) (code "$worker.ret2.over" overAfter))
  -- a loop's twin is the loop: its call of itself goes to the twin
  let (walkTwinned,walkMade)=twin loops as [DefinitionCallee "walk"] walkFn
  check "a loop's twin calls itself" (walkMade==1 && verifyClosed types walkTwinned==Right ()
    && maybe False (names "$worker.ret2.walk" . codeBody) (code "$worker.ret2.walk" walkTwinned))

  -- elaboration binds a case's scrutinee: case split x x of (q, r) -> q is
  -- let t = split x x in case t of (q, r) -> q | _ -> fail
  let tupleP qs=Pattern pair "p" (TuplePattern (map bindP qs))
      wild=Pattern pair "_" Wildcard
      caseTail s alts=e int (MatchTail CaseMatch [s] alts (e int (Fail "case: no matching pattern")))
      x5=b 23 int;t5=b 24 pair;q5=b 25 int;r5=b 26 int
      bound=close (Function "bound" [x5] (e int (Let t5 (invoke pair "split" [ref x5,ref x5])
        (caseTail (ref t5) [Alternative [tupleP [q5,r5]] [] (ref q5)]))))
      (boundAfter,boundMoved)=right (redirectReturnsClosed types known as library bound)
  check "a let read only as a case's scrutinee is a site" (sitesClosed known as bound==S.singleton (DefinitionCallee "split"))
  check "the let of a case's scrutinee calls the twin" (boundMoved && verifyClosed types boundAfter==Right ()
    && (case exprNode (functionBody (closedRoot boundAfter)) of
          Let _ rhs _ | CodeCall (CodeId "$worker.ret2.split") [] _<-exprNode rhs->True
          _->False))
  -- an alias of the local counts as the local; a wildcard arm does not read it
  let x6=b 27 int;t6=b 28 pair;t7=b 29 pair;q6=b 30 int;r6=b 31 int
      aliased=close (Function "aliased" [x6] (e int (Let t6 (invoke pair "split" [ref x6,ref x6])
        (e int (Let t7 (ref t6) (caseTail (ref t7) [Alternative [tupleP [q6,r6]] [] (ref r6),Alternative [wild] [] (ref x6)]))))))
  check "a case through another name for the local is a site" (sitesClosed known as aliased==S.singleton (DefinitionCallee "split"))
  -- a case written over the call itself
  let x7=b 32 int;q7=b 33 int;r7=b 34 int
      direct=close (Function "direct" [x7] (e int (Match CaseMatch [invoke pair "split" [ref x7,ref x7]] [Alternative [tupleP [q7,r7]] [] (ref q7)])))
      (directAfter,directMoved)=right (redirectReturnsClosed types known as library direct)
  check "a case over a call is a site" (sitesClosed known as direct==S.singleton (DefinitionCallee "split")
    && directMoved && verifyClosed types directAfter==Right () && names "$worker.ret2.split" (functionBody (closedRoot directAfter)))
  -- the local read whole, in an arm or by a pattern that binds it
  let x8=b 35 int;t8=b 36 pair;q8=b 37 int;r8=b 38 int;p8=b 39 pair
      escapes=close (Function "escapes" [x8] (e int (Let t8 (invoke pair "split" [ref x8,ref x8])
        (caseTail (ref t8) [Alternative [tupleP [q8,r8]] [] (invoke int "observe" [ref t8])]))))
      binds=close (Function "binds" [x8] (e int (Let t8 (invoke pair "split" [ref x8,ref x8])
        (caseTail (ref t8) [Alternative [bindP p8] [] (invoke int "observe" [ref p8])]))))
  check "a local also read whole in an arm is not a site" (S.null (sitesClosed known as escapes))
  check "a case whose pattern binds the value whole is not a site" (S.null (sitesClosed known as binds))
  -- an inlined clause function matches all its parameters at once:
  --   also (q, r) y = q + y      let t = split x x in (also's match over t and x)
  let x10=b 90 int;t10=b 91 pair;q10=b 92 int;r10=b 93 int;y10=b 94 int;p10=b 95 pair
      clauseTail ss alts=e int (MatchTail (FunctionMatch "also") ss alts (e int (Fail "no matching clause for also")))
      inlined=close (Function "inlined" [x10] (e int (Let t10 (invoke pair "split" [ref x10,ref x10])
        (clauseTail [ref t10,ref x10] [Alternative [tupleP [q10,r10],bindP y10] [] (invoke int "+" [ref q10,ref y10])]))))
      (inlinedAfter,inlinedMoved)=right (redirectReturnsClosed types known as library inlined)
      clauseWhole=close (Function "clauseWhole" [x10] (e int (Let t10 (invoke pair "split" [ref x10,ref x10])
        (clauseTail [ref t10,ref x10] [Alternative [bindP p10,bindP y10] [] (invoke int "observe" [ref p10])]))))
      clauseTwice=close (Function "clauseTwice" [x10] (e int (Let t10 (invoke pair "split" [ref x10,ref x10])
        (clauseTail [ref t10,ref t10] [Alternative [tupleP [q10,r10],wild] [] (ref q10)]))))
  check "a clause match that takes the product apart at one parameter is a site" (sitesClosed known as inlined==S.singleton (DefinitionCallee "split"))
  check "the let of a clause match's parameter calls the twin" (inlinedMoved && verifyClosed types inlinedAfter==Right ()
    && (case exprNode (functionBody (closedRoot inlinedAfter)) of
          Let _ rhs _ | CodeCall (CodeId "$worker.ret2.split") [] _<-exprNode rhs->True
          _->False))
  check "a clause match that binds the product whole is not a site" (S.null (sitesClosed known as clauseWhole))
  check "a clause match over the product at two parameters is not a site" (S.null (sitesClosed known as clauseTwice))
  -- a record's fields read by name
  let rec=TRec (RExt "a" int (RExt "c" int RNil))
      ra=b 40 int;rc=b 41 int
      record=close (Function "record" [ra,rc] (e rec (RecordValue [("a",ref ra),("c",ref rc)])))
      x9=b 42 int;t9=b 43 rec
      field name=e int (RecordField (ref t9) [name])
      reads=close (Function "reads" [x9] (e int (Let t9 (invoke rec "record" [ref x9,ref x9]) (invoke int "+" [field "a",field "c"]))))
      as3=answers [record]
      known3=admitted S.empty 2 8 as3
  check "a let of a record read by its fields is a site" (M.member (DefinitionCallee "record") known3
    && sitesClosed known3 as3 reads==S.singleton (DefinitionCallee "record"))
  -- One leaf returns the input as-is. Only the private twin should
  -- unpack it, and both branches must use the same shape.
  let original=b 120 rec; flag=b 121 bool
      keep=close (Function "keep" [flag,original] (e rec (If (ref flag) (ref original)
        (e rec (RecordValue [("a",e int (IntValue 2)),("c",e int (IntValue 3))])))))
      aKeep=answers [keep]
      kKeep=admitted S.empty 2 8 aKeep
      (withKeep,countKeep)=twin kKeep aKeep [DefinitionCallee "keep"] keep
  check "unchanged record parameter supplies fields to the private result"
    (countKeep==1 && verifyClosed types withKeep==Right () && show (closedRoot withKeep)==show (closedRoot keep)
      && maybe False (names "RecordField" . codeBody) (code "$worker.ret2.keep" withKeep))
  -- clauses with a guard share their rest through a join point:
  --   pick 0 flag | flag = (0, 0)
  --   pick n _ = (n, n)
  let n0=b 44 int;f0=b 45 bool;n1=b 46 int;f1=b 47 bool
      zero=Pattern int "0" (IntegerPattern 0)
      clauses=close (Function "pick" [n0,f0] (e pair (Match (FunctionMatch "pick") [ref n0,ref f0]
        [Alternative [zero,bindP f1] [BoolGuard (ref f1)] (tuple [ref n0,ref n0])
        ,Alternative [bindP n1,Pattern bool "_" Wildcard] [] (tuple [ref n1,ref n1])])))
      joins=[k | (k,c)<-M.toList (closedCode clauses),codeKind c==JoinCode]
      as4=answers [clauses]
      known4=admitted S.empty 2 8 as4
  check "clauses with a guard share their rest through a join point" (length joins==1)
  let [join]=joins
      CodeId joinName=join
      wanted4=[DefinitionCallee "pick",CodeCallee join]
      (pickTwinned,pickMade)=twin known4 as4 wanted4 clauses
      joinTwin=code ("$worker.ret2."++joinName) pickTwinned
  check "a result through a join point is the join's product" (M.lookup (DefinitionCallee "pick") known4==Just two
    && M.lookup (CodeCallee join) known4==Just two)
  check "the join point gets a twin that is a join point with the same captures" (pickMade==2 && verifyClosed types pickTwinned==Right ()
    && maybe False (\c->codeKind c==JoinCode && length (codeCaptures c)==maybe 0 (length . codeCaptures) (M.lookup join (closedCode clauses))) joinTwin)
  check "the function's twin jumps to the join point's twin" (maybe False (names ("$worker.ret2."++joinName) . codeBody) (code "$worker.ret2.pick" pickTwinned))
  check "a join point no twin reaches gets no twin" (snd (twin known4 as4 [] clauses)==0)
  let x10=b 48 int;q10=b 49 int;r10=b 50 int
      usePick=close (Function "usePick" [x10] (takes [q10,r10] (invoke pair "pick" [ref x10,e bool (BoolValue True)]) (ref q10)))
      (usePickAfter,usePickMoved)=right (redirectReturnsClosed types known4 as4 (right (codeLibrary [pickTwinned])) usePick)
  check "a site of a function with a join point calls its twin" (usePickMoved && verifyClosed types usePickAfter==Right ()
    && names "$worker.ret2.pick" (functionBody (closedRoot usePickAfter)))
  -- a parameter open in its row takes a record with more fields:
  --   both r = (r.a, r.a)            r : { a : Int | p }
  --   useBoth x = let (q, s) = both { a = x, c = x } in q
  let open=TRec (RExt "a" int (RV 9))
      closedRec=TRec (RExt "a" int (RExt "c" int RNil))
      r11=b 51 open
      bothFn=close (Function "both" [r11] (tuple [e int (RecordField (ref r11) ["a"]),e int (RecordField (ref r11) ["a"])]))
      x11=b 52 int;q11=b 53 int;s11=b 54 int
      record11=e closedRec (RecordValue [("a",ref x11),("c",ref x11)])
      useBoth=close (Function "useBoth" [x11] (takes [q11,s11] (invoke pair "both" [record11]) (ref q11)))
      as5=answers [bothFn]
      known5=admitted S.empty 2 8 as5
      (bothTwinned,bothMade)=twin known5 as5 [DefinitionCallee "both"] bothFn
      (useBothAfter,useBothMoved)=right (redirectReturnsClosed types known5 as5 (right (codeLibrary [bothTwinned])) useBoth)
  check "a call that gives a row-open parameter more fields is a site" (M.member (DefinitionCallee "both") known5
    && sitesClosed known5 as5 useBoth==S.singleton (DefinitionCallee "both"))
  check "the call of a row-open function calls its twin" (bothMade==1 && verifyClosed types bothTwinned==Right ()
    && useBothMoved && verifyClosed types useBothAfter==Right () && names "$worker.ret2.both" (functionBody (closedRoot useBothAfter)))
  -- a code entry that keeps a value of its caller, as callback specialization
  -- copies a walker:
  --   outer k x = let (q, s) = entry[k] x in q        entry[k] y = (y + k, k)
  let base=close (Function "outer" [b 55 int,b 56 int] (e int (IntValue 0)))
      [k12,x12]=functionParameters (closedRoot base)
      q12=b 57 int;s12=b 58 int;kc=b 59 int;y12=b 60 int
      entryId=CodeId "$typed.mono.outer.0"
      entry=CodeFunction entryId EntryCode [kc] [y12] (tuple [invoke int "+" [ref y12,ref kc],ref kc])
      callEntry=e pair (CodeCall entryId [binderId k12] [ref x12])
      outer=right (rewriteClosed types (\root codes->Right (root {functionBody=takes [q12,s12] callEntry (ref q12)},M.insert entryId entry codes)) base)
      as6=answers [outer]
      known6=admitted S.empty 2 8 as6
      twinId=CodeId "$worker.ret2.$typed.mono.outer.0"
      (outerTwinned,outerMade)=twin known6 as6 [CodeCallee entryId] outer
      (outerAfter,outerMoved)=right (redirectReturnsClosed types known6 as6 none outerTwinned)
      calls x=[(k,cs) | CodeCall k cs _<-map exprNode (nodes x)]
  check "a code entry with captures is admitted" (M.lookup (CodeCallee entryId) known6==Just two)
  check "a call that hands a code entry its captures is a site" (sitesClosed known6 as6 outer==S.singleton (CodeCallee entryId))
  check "the code entry's twin is a code entry with the same captures" (outerMade==1 && verifyClosed types outerTwinned==Right ()
    && maybe False (\c->codeKind c==EntryCode && map binderType (codeCaptures c)==[int]) (M.lookup twinId (closedCode outerTwinned)))
  check "the site hands the twin the captures it handed the entry" (outerMoved && verifyClosed types outerAfter==Right ()
    && calls (functionBody (closedRoot outerAfter))==[(twinId,[binderId k12])])
  -- one field: the twin answers the field, as any function answers a value
  --   Box = Type (Box Int).   Opt = Type (Some Int | None).
  let boxT=TC "Box";optT=TC "Opt"
      types1=TypeContext [] (M.fromList [("Box",Forall [] [] (TFn int boxT)),("Some",Forall [] [] (TFn int optT)),("None",Forall [] [] optT)])
      close1 fn=right (evalState (closeFunction space freshName types1 fn) 0)
        where freshName _=do n<-get;put (n+1);pure ("closed1."++show (n::Int))
      answers1 fs=M.fromList (concatMap (answersClosed types1) fs)
      twin1 known' as' wanted f=right (twinsClosed space types1 known' as' (S.fromList wanted) none f)
      box x=e boxT (Construct "Box" [x])
      boxP v=Pattern boxT "Box v" (ConstructorPattern "Box" [bindP v])
      someP v=Pattern optT "Some v" (ConstructorPattern "Some" [bindP v])
      noneP=Pattern optT "None" (ConstructorPattern "None" [])
      one k=Product (ConstructorShape k) 1
      result c f=fmap (exprType . codeBody) (M.lookup (CodeId c) (closedCode f))
  --   boxed a = Box (a + 1)          some a = Some a
  --   pickBox flag a = if flag then Box a else fail
  --   thru a = boxed a               overBox a = boxed a, under a region
  let a20=b 61 int;a21=b 62 int;f22=b 63 bool;a22=b 64 int;a23=b 65 int;a24=b 66 int
      boxedFn=close1 (Function "boxed" [a20] (box (invoke int "+" [ref a20,e int (IntValue 1)])))
      someFn=close1 (Function "some" [a21] (e optT (Construct "Some" [ref a21])))
      pickFn=close1 (Function "pickBox" [f22,a22] (e boxT (If (ref f22) (box (ref a22)) (e boxT (Fail "no box")))))
      thruFn=close1 (Function "thru" [a23] (invoke boxT "boxed" [ref a23]))
      overBoxFn=close1 (Function "overBox" [a24] (e boxT (CallRegion (invoke boxT "boxed" [ref a24]))))
      ones=[boxedFn,someFn,pickFn,thruFn,overBoxFn]
      as7=answers1 ones
      known7=admitted S.empty 1 8 as7
  check "a function that writes a one-field constructor is admitted from width one" (M.lookup (DefinitionCallee "boxed") known7==Just (one "Box")
    && M.lookup (DefinitionCallee "some") known7==Just (one "Some") && M.lookup (DefinitionCallee "pickBox") known7==Just (one "Box")
    && M.lookup (DefinitionCallee "thru") known7==Just (one "Box") && M.lookup (DefinitionCallee "overBox") known7==Just (one "Box"))
  check "a one-field product is not admitted from width two" (M.notMember (DefinitionCallee "boxed") (admitted S.empty 2 8 as7))
  let (boxedTwinned,boxedMade)=twin1 known7 as7 [DefinitionCallee "boxed"] boxedFn
  check "a one-field twin answers the field: its type is the field's" (boxedMade==1 && verifyClosed types1 boxedTwinned==Right ()
    && result "$worker.ret1.boxed" boxedTwinned==Just int && not (names "Construct" (fmap codeBody (code "$worker.ret1.boxed" boxedTwinned))))
  let (pickTwinned1,_)=twin1 known7 as7 [DefinitionCallee "pickBox"] pickFn
  check "a failure in a one-field twin is a failure of the field's type" (verifyClosed types1 pickTwinned1==Right ()
    && result "$worker.ret1.pickBox" pickTwinned1==Just int && names "Fail" (fmap codeBody (code "$worker.ret1.pickBox" pickTwinned1)))
  -- useBox x = let Box v = boxed x in v
  let x13=b 67 int;v13=b 68 int
      useBox=close1 (Function "useBox" [x13] (e int (LetPattern (boxP v13) (invoke boxT "boxed" [ref x13]) (ref v13))))
      lib7=right (codeLibrary [boxedTwinned])
      (useBoxAfter,useBoxMoved)=right (redirectReturnsClosed types1 known7 as7 lib7 useBox)
  check "a one-field pattern binding of a call is a site" (sitesClosed known7 as7 useBox==S.singleton (DefinitionCallee "boxed"))
  check "the binding binds the field the twin answers" (useBoxMoved && verifyClosed types1 useBoxAfter==Right ()
    && (case exprNode (functionBody (closedRoot useBoxAfter)) of
          Let v rhs _ | CodeCall (CodeId "$worker.ret1.boxed") [] _<-exprNode rhs->binderId v==binderId v13 && exprType rhs==int
          _->False))
  -- useSome x = case some x of Some v -> v | None -> 0
  let x14=b 69 int;v14=b 70 int
      useSome=close1 (Function "useSome" [x14] (e int (Match CaseMatch [invoke optT "some" [ref x14]]
        [Alternative [someP v14] [] (ref v14),Alternative [noneP] [] (e int (IntValue 0))])))
      (someTwinned,_)=twin1 known7 as7 [DefinitionCallee "some"] someFn
      (useSomeAfter,useSomeMoved)=right (redirectReturnsClosed types1 known7 as7 (right (codeLibrary [someTwinned])) useSome)
  check "a case whose other arms are of other constructors is a one-field site" (sitesClosed known7 as7 useSome==S.singleton (DefinitionCallee "some"))
  check "the case matches the field, and the arms of other constructors go" (useSomeMoved && verifyClosed types1 useSomeAfter==Right ()
    && (case exprNode (functionBody (closedRoot useSomeAfter)) of
          -- closing binds the scrutinee: the local holds the field, one arm is left
          Let t rhs body | CodeCall (CodeId "$worker.ret1.some") [] _<-exprNode rhs,exprType rhs==int,
            MatchTail CaseMatch [s] [Alternative [q] [] _] _<-exprNode body,Var (Local u)<-exprNode s,u==binderId t,Bind _<-patNode q->True
          Match CaseMatch [s] [Alternative [q] [] _] | CodeCall (CodeId "$worker.ret1.some") [] _<-exprNode s,Bind _<-patNode q->True
          _->False))
  -- caseSome x = let t = some x in case t of None -> 0 | Some v -> v
  let x15=b 71 int;t15=b 72 optT;v15=b 73 int
      caseSome=close1 (Function "caseSome" [x15] (e int (Let t15 (invoke optT "some" [ref x15])
        (e int (MatchTail CaseMatch [ref t15] [Alternative [noneP] [] (e int (IntValue 0)),Alternative [someP v15] [] (ref v15)]
          (e int (Fail "case: no matching pattern")))))))
      (caseSomeAfter,caseSomeMoved)=right (redirectReturnsClosed types1 known7 as7 (right (codeLibrary [someTwinned])) caseSome)
  check "a local read only by cases is a one-field site" (sitesClosed known7 as7 caseSome==S.singleton (DefinitionCallee "some"))
  check "the local holds the field, and its case matches it" (caseSomeMoved && verifyClosed types1 caseSomeAfter==Right ()
    && (case exprNode (functionBody (closedRoot caseSomeAfter)) of
          Let t rhs body | CodeCall (CodeId "$worker.ret1.some") [] _<-exprNode rhs,binderType t==int,
                           MatchTail CaseMatch [_] [Alternative [_] [] _] _<-exprNode body->True
          _->False))
  --   onlyNone x = case some x of None -> 0
  let x16=b 74 int
      onlyNone=close1 (Function "onlyNone" [x16] (e int (Match CaseMatch [invoke optT "some" [ref x16]] [Alternative [noneP] [] (e int (IntValue 0))])))
  check "a case left with no arm that runs is not a site" (S.null (sitesClosed known7 as7 onlyNone))
  -- a forwarding twin takes the callee's answer apart until the callee's twin is there
  let (thruTwinned,thruMade)=twin1 known7 as7 [DefinitionCallee "thru"] thruFn
      (thruAfter,_)=right (redirectReturnsClosed types1 known7 as7 (right (codeLibrary [boxedTwinned,thruTwinned])) thruTwinned)
  check "a one-field twin's result call waits for the callee's twin" (thruMade==1 && verifyClosed types1 thruTwinned==Right ()
    && result "$worker.ret1.thru" thruTwinned==Just int && not (names "$worker.ret1.boxed" (fmap codeBody (code "$worker.ret1.thru" thruTwinned))))
  check "then it calls the callee's twin" (verifyClosed types1 thruAfter==Right ()
    && names "$worker.ret1.boxed" (fmap codeBody (code "$worker.ret1.thru" thruAfter)))
  let (overBoxTwinned,_)=twin1 known7 as7 [DefinitionCallee "overBox"] overBoxFn
      (overBoxAfter,_)=right (redirectReturnsClosed types1 known7 as7 (right (codeLibrary [boxedTwinned,overBoxTwinned])) overBoxTwinned)
  check "a one-field twin's result under a region is taken apart where it is" (verifyClosed types1 overBoxAfter==Right ()
    && result "$worker.ret1.overBox" overBoxAfter==Just int
    && maybe False (\c->names "CallRegion" (codeBody c) && not (names "$worker.ret1.boxed" (codeBody c))) (code "$worker.ret1.overBox" overBoxAfter))
  -- a record of one field read by its field
  --   rec1 a = { a = a }        recRead x = let t = rec1 x in t.a
  let rec1T=TRec (RExt "a" int RNil)
      a25=b 75 int;x17=b 76 int;t17=b 77 rec1T
      rec1Fn=close1 (Function "rec1" [a25] (e rec1T (RecordValue [("a",ref a25)])))
      recRead=close1 (Function "recRead" [x17] (e int (Let t17 (invoke rec1T "rec1" [ref x17]) (e int (RecordField (ref t17) ["a"])))))
      as8=answers1 [rec1Fn]
      known8=admitted S.empty 1 8 as8
      (rec1Twinned,_)=twin1 known8 as8 [DefinitionCallee "rec1"] rec1Fn
      (recReadAfter,recReadMoved)=right (redirectReturnsClosed types1 known8 as8 (right (codeLibrary [rec1Twinned])) recRead)
  check "a record of one field read by its field is a site" (M.lookup (DefinitionCallee "rec1") known8==Just (Product (RecordShape ["a"]) 1)
    && sitesClosed known8 as8 recRead==S.singleton (DefinitionCallee "rec1"))
  check "the field read is the field the twin answers" (recReadMoved && verifyClosed types1 recReadAfter==Right ()
    && verifyClosed types1 rec1Twinned==Right () && result "$worker.ret1.rec1" rec1Twinned==Just int
    && not (names "RecordField" (functionBody (closedRoot recReadAfter))))
  let directRead=close1 (Function "directRead" [x17] (e int (RecordField (invoke rec1T "rec1" [ref x17]) ["a"])))
      (directReadAfter,movedRead)=right (redirectReturnsClosed types1 known8 as8 (right (codeLibrary [rec1Twinned])) directRead)
  check "a direct projection uses the single-field twin"
    (movedRead && verifyClosed types1 directReadAfter==Right () && names "$worker.ret1.rec1" (functionBody (closedRoot directReadAfter)))
  -- a list literal answered is its first cell
  --   three a = [a, a, a]
  --   useThree x = let t = three x in case t of Nil -> 0 | Cons h r -> h
  let listT=TAp (TC "List") int
      types2=TypeContext [] (M.fromList [("Nil",Forall [0] [] (TAp (TC "List") (TV 0))),
        ("Cons",Forall [0] [] (TFn (TV 0) (TFn (TAp (TC "List") (TV 0)) (TAp (TC "List") (TV 0)))))])
      close2 fn=right (evalState (closeFunction space freshName2 types2 fn) 0)
      freshName2 _=do n<-get;put (n+1);pure ("closed"++show (n::Int))
      a26=b 78 int;x18=b 79 int;t18=b 80 listT;h18=b 81 int;r18=b 82 listT
      threeFn=close2 (Function "three" [a26] (e listT (ListValue [ref a26,ref a26,ref a26])))
      nilP=Pattern listT "Nil" (ConstructorPattern "Nil" [])
      consP=Pattern listT "Cons h r" (ConstructorPattern "Cons" [bindP h18,bindP r18])
      useThree=close2 (Function "useThree" [x18] (e int (Let t18 (invoke listT "three" [ref x18])
        (e int (MatchTail CaseMatch [ref t18] [Alternative [nilP] [] (e int (IntValue 0)),Alternative [consP] [] (ref h18)]
          (e int (Fail "case: no matching pattern")))))))
      as9=M.fromList (concatMap (answersClosed types2) [threeFn])
      known9=admitted S.empty 2 8 as9
      (threeTwinned,threeMade)=right (twinsClosed space types2 known9 as9 (S.singleton (DefinitionCallee "three")) none threeFn)
      (useThreeAfter,useThreeMoved)=right (redirectReturnsClosed types2 known9 as9 (right (codeLibrary [threeTwinned])) useThree)
  check "a list literal of one element or more is a Cons product" (M.lookup (DefinitionCallee "three") known9==Just (Product (ConstructorShape "Cons") 2))
  check "the twin writes the literal as its first cell" (threeMade==1 && verifyClosed types2 threeTwinned==Right ()
    && maybe False (\c->case exprNode (codeBody c) of
         Construct "Cons" [_,rest] | ListValue [_,_]<-exprNode rest->True
         _->False) (code "$worker.ret2.three" threeTwinned))
  check "a case over it whose other arm is Nil is a site" (sitesClosed known9 as9 useThree==S.singleton (DefinitionCallee "three"))
  check "the site calls the twin and the Nil arm goes" (useThreeMoved && verifyClosed types2 useThreeAfter==Right ()
    && names "$worker.ret2.three" (functionBody (closedRoot useThreeAfter))
    && not (names "\"Nil\"" (functionBody (closedRoot useThreeAfter))))
  putStrLn "typed product return admission, twin, site and region checks PASS"
