-- Product returns on typed Core (Core.Typed.ProductReturns): which functions
-- answer in registers, which call sites reach the twins, and that every
-- result is checked closed code.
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
  putStrLn "typed product return admission, twin, site and region checks PASS"
