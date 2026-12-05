-- Product returns on typed Core (Core.Typed.ProductReturns): which functions
-- answer in registers, which call sites reach the twins, and that every
-- result is checked closed code.
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.FieldWorkers (Callee(..),Product(..),Shape(..))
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
  putStrLn "typed product return admission, twin, site and region checks PASS"
