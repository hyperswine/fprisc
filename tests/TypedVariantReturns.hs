-- Variant returns on typed Core (Core.Typed.VariantReturns): which sums may
-- travel as words, which functions answer one in registers, which lets and
-- cases read it, and that every result is checked closed code.
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.FieldWorkers (Callee(..))
import Core.Typed.VariantReturns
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
opt t=TAp (TC "Opt") t
three=TC "Three"
listInt=TAp (TC "List") int
b n ty=Binder (BinderId (Namespace "variants-test") n) ("v"++show n) (Forall [] [] ty) (linShapeT [] ty)
e ty node=Expr ty (linShapeT [] ty) Generated Nothing node
ref x=e (binderType x) (Var (Local (binderId x)))
bindP x=Pattern (binderType x) "p" (Bind x)
invoke result name args=foldl (\f a->case exprType f of TFn _ ty->e ty (Apply f a);_->error "test arrow") start args
  where ty=foldr (TFn . exprType) result args
        start=e ty (Var (Global name (Forall [] [] ty)))
-- Opt a = None | Some a; Three = One | Two Int | Many Int Int; Boxed = Empty | Full (List Int)
constructors=M.fromList
  [("None",Forall [0] [] (opt (TV 0))),("Some",Forall [0] [] (TFn (TV 0) (opt (TV 0)))),
   ("One",Forall [] [] three),("Two",Forall [] [] (TFn int three)),("Many",Forall [] [] (TFn int (TFn int three))),
   ("Empty",Forall [] [] (TC "Boxed")),("Full",Forall [] [] (TFn listInt (TC "Boxed"))),
   ("Shut",Forall [] [] (TC "Door")),("Open",Forall [] [] (TFn int (TC "Door")))]
layouts=M.fromList [("None",(900,0,0)),("Some",(900,1,1)),("One",(901,0,0)),("Two",(901,1,1)),("Many",(901,2,2)),
  ("Empty",(902,0,0)),("Full",(902,1,1)),("Shut",(903,0,0)),("Open",(903,1,1))]
types=TypeContext ["Door"] constructors
space=Namespace "pass"
close fn=right (evalState (closeFunction space freshName types fn) 0)
  where freshName _=do n<-get;put (n+1);pure ("closed"++show (n::Int))
none=right (codeLibrary [])
answers fs=M.fromList (concatMap (answersClosed types layouts 8) fs)
twin known as wanted f=right (twinsClosed space types known as (S.fromList wanted) none f)
code name f=M.lookup (CodeId name) (closedCode f)
names text x=text `isInfixOf` show x
some x=e (opt (exprType x)) (Construct "Some" [x])
nothing t=e (opt t) (Var (Global "None" (Forall [] [] (opt t))))
alt p body=Alternative [p] [] body
someP x=Pattern (opt (binderType x)) "Some" (ConstructorPattern "Some" [bindP x])
noneP t=Pattern (opt t) "None" (ConstructorPattern "None" [])
caseOf s alts=e (case alts of Alternative _ _ arm:_->exprType arm;_->int) (Match CaseMatch [s] alts)

main=do
  check "an Opt of an Int travels as two words" (variantsOf types layouts 8 (opt int)==Just (Variants 900 (M.fromList [(0,0),(1,1)])))
  check "boxed numeric variant payloads fit the two-word convention"
    (all (\n->fmap variantWidth (variantsOf types layouts 2 (opt (TC n)))==Just 2) ["F32","F64","I32","I64"])
  check "an Opt of a type variable travels as two words" (variantsOf types layouts 8 (opt (TV 3))/=Nothing)
  check "a sum's widest constructor sets the width" (fmap variantWidth (variantsOf types layouts 8 three)==Just 3
    && variantsOf types layouts 2 three==Nothing)
  check "a field that is not one word keeps the cell" (variantsOf types layouts 8 (TC "Boxed")==Nothing
    && variantsOf types layouts 8 (opt listInt)==Nothing)
  check "a linear sum keeps the cell" (variantsOf types layouts 8 (TC "Door")==Nothing)

  -- pick a flag = if flag then Some a else None
  let a=b 0 int;flag=b 1 bool
      pickFn=close (Function "pick" [a,flag] (e (opt int) (If (ref flag) (some (ref a)) (nothing int))))
  -- seek a flag = if flag then pick a flag else seek a flag (a loop through pick)
  let s=b 2 int;sflag=b 3 bool
      seekFn=close (Function "seek" [s,sflag] (e (opt int) (If (ref sflag) (invoke (opt int) "pick" [ref s,ref sflag]) (invoke (opt int) "seek" [ref s,ref sflag]))))
  -- keep o = o (a value passed in)
  let o=b 4 (opt int)
      keepFn=close (Function "keep" [o] (ref o))
  -- mixed a = unknown a
  let m=b 5 int
      mixedFn=close (Function "mixed" [m] (invoke (opt int) "unknown" [ref m]))
  let functions=[pickFn,seekFn,keepFn,mixedFn]
      as=answers functions
      known=admitted S.empty as
      two=Variants 900 (M.fromList [(0,0),(1,1)])
  check "a function that writes the sum's constructors at its result is admitted" (M.lookup (DefinitionCallee "pick") known==Just two)
  check "a loop forwarding to an admitted function is admitted" (M.lookup (DefinitionCallee "seek") known==Just two)
  check "a loop with a planned region is left out" (M.notMember (DefinitionCallee "seek") (admitted (S.singleton "seek") as))
  check "a result that is a value passed in keeps the function as it is" (M.notMember (DefinitionCallee "keep") known)
  check "a result from a function that is not admitted keeps the function as it is" (M.notMember (DefinitionCallee "mixed") known)

  -- look x = let t = pick x True in case t of Some v -> v | None -> 0
  let x=b 10 int;t=b 11 (opt int);v=b 12 int
      lookBody=e int (Let t (invoke (opt int) "pick" [ref x,e bool (BoolValue True)])
        (caseOf (ref t) [alt (someP v) (ref v),alt (noneP int) (e int (IntValue 0))]))
      lookFn=close (Function "look" [x] lookBody)
  check "a let read only by a case of the sum's constructors is a site" (sitesClosed layouts known as lookFn==S.singleton (DefinitionCallee "pick"))
  let (pickAfter,pickMade)=twin known as [DefinitionCallee "pick"] pickFn
  check "the function a site reaches gets a twin" (pickMade==1 && verifyClosed types pickAfter==Right ()
    && maybe False (\c->length (codeParameters c)==2 && null (codeCaptures c)) (code "$worker.ret2.$variant.pick" pickAfter))
  check "a function no site reaches gets no twin" (snd (twin known as [] pickFn)==0)
  check "a second run finds the twin already there" (snd (twin known as [DefinitionCallee "pick"] pickAfter)==0)
  check "the twin's name says it answers in registers" (isVariantTwin "$worker.ret2.$variant.pick" && not (isVariantTwin "$worker.ret2.pick"))
  let library=right (codeLibrary [pickAfter])
      (lookAfter,moved)=right (redirectClosed types layouts known as library lookFn)
  check "the site calls the twin" (moved && names "$worker.ret2.$variant.pick" (functionBody (closedRoot lookAfter)) && verifyClosed types lookAfter==Right ())

  -- direct x = case pick x True of Some v -> v | _ -> 1
  let y=b 13 int;w=b 14 int
      directFn=close (Function "direct" [y] (caseOf (invoke (opt int) "pick" [ref y,e bool (BoolValue True)])
        [alt (someP w) (ref w),alt (Pattern (opt int) "_" Wildcard) (e int (IntValue 1))]))
  check "a case over a call is a site" (sitesClosed layouts known as directFn==S.singleton (DefinitionCallee "pick"))
  let (directAfter,directMoved)=right (redirectClosed types layouts known as library directFn)
  check "a case over a call calls the twin" (directMoved && verifyClosed types directAfter==Right ()
    && names "$worker.ret2.$variant.pick" (functionBody (closedRoot directAfter)))

  -- ticked x = let t = (tick; pick x True) in case t of Some v -> v | None -> 0
  let tx=b 24 int;tt=b 25 (opt int);tv=b 26 int
      tick inner=e (exprType inner) (Sequence (e (TC "Unit") EntryTick) inner)
      tickedFn=close (Function "ticked" [tx] (e int (Let tt (tick (invoke (opt int) "pick" [ref tx,e bool (BoolValue True)]))
        (caseOf (ref tt) [alt (someP tv) (ref tv),alt (noneP int) (e int (IntValue 0))]))))
      (tickedAfter,tickedMoved)=right (redirectClosed types layouts known as library tickedFn)
  check "a let of a call after entry ticks is a site" (sitesClosed layouts known as tickedFn==S.singleton (DefinitionCallee "pick"))
  check "a site after entry ticks calls the twin after the ticks" (tickedMoved && verifyClosed types tickedAfter==Right ()
    && names "EntryTick" (functionBody (closedRoot tickedAfter)) && names "$worker.ret2.$variant.pick" (functionBody (closedRoot tickedAfter)))

  -- whole x = let t = pick x True in observe t
  let z=b 15 int;t2=b 16 (opt int)
      wholeFn=close (Function "whole" [z] (e int (Let t2 (invoke (opt int) "pick" [ref z,e bool (BoolValue True)]) (invoke int "observe" [ref t2]))))
  check "a result kept whole is not a site" (S.null (sitesClosed layouts known as wholeFn)
    && not (snd (right (redirectClosed types layouts known as library wholeFn))))
  -- bound x = let t = pick x True in case t of u -> observe u
  let z2=b 17 int;t3=b 18 (opt int);u=b 19 (opt int)
      boundFn=close (Function "bound" [z2] (e int (Let t3 (invoke (opt int) "pick" [ref z2,e bool (BoolValue True)])
        (caseOf (ref t3) [alt (bindP u) (invoke int "observe" [ref u])]))))
  check "a case that binds the value whole is not a site" (S.null (sitesClosed layouts known as boundFn))

  -- a forwarding function's twin calls the callee's twin, once that exists
  let (seekTwinned,seekMade)=twin known as [DefinitionCallee "seek",DefinitionCallee "pick"] seekFn
      image=right (codeLibrary [pickAfter,seekTwinned])
      (seekAfter,seekMoved)=right (redirectClosed types layouts known as image seekTwinned)
  check "a twin's result calls wait for the callees' twins" (seekMade==1
    && maybe False (not . names "$worker.ret2.$variant.pick" . codeBody) (code "$worker.ret2.$variant.seek" seekTwinned))
  check "a twin's result calls go to the callees' twins, its own included" (seekMoved && verifyClosed types seekAfter==Right ()
    && maybe False (\c->names "$worker.ret2.$variant.pick" (codeBody c) && names "$worker.ret2.$variant.seek" (codeBody c)) (code "$worker.ret2.$variant.seek" seekAfter))

  -- a region's exit: held x = let t = <region> pick x True in case t of ...; over a = <region> pick a True
  let r=b 20 int;t4=b 21 (opt int);v4=b 22 int;q=b 23 int
      region inner=e (exprType inner) (CallRegion inner)
      heldFn=close (Function "held" [r] (e int (Let t4 (region (invoke (opt int) "pick" [ref r,e bool (BoolValue True)]))
        (caseOf (ref t4) [alt (someP v4) (ref v4),alt (noneP int) (e int (IntValue 0))]))))
      overFn=close (Function "over" [q] (region (invoke (opt int) "pick" [ref q,e bool (BoolValue True)])))
      as2=answers (overFn:functions)
      known2=admitted S.empty as2
  check "a let of a call under a region is a site" (sitesClosed layouts known as heldFn==S.singleton (DefinitionCallee "pick"))
  let (heldAfter,_)=right (redirectClosed types layouts known as library heldFn)
  check "a site under a region calls the twin under the region" (verifyClosed types heldAfter==Right ()
    && names "CallRegion" (functionBody (closedRoot heldAfter)) && names "$worker.ret2.$variant.pick" (functionBody (closedRoot heldAfter)))
  check "a result through a region exit forwards to the callee" (M.lookup (DefinitionCallee "over") known2==Just two)
  let (overTwinned,_)=twin known2 as2 [DefinitionCallee "over",DefinitionCallee "pick"] overFn
      image2=right (codeLibrary [pickAfter,overTwinned])
      (overAfter,_)=right (redirectClosed types layouts known2 as2 image2 overTwinned)
  check "a twin's result under a region calls the callee's twin under the region" (verifyClosed types overAfter==Right ()
    && maybe False (\c->names "$worker.ret2.$variant.pick" (codeBody c) && names "CallRegion" (codeBody c)) (code "$worker.ret2.$variant.over" overAfter))
  putStrLn "typed variant return layout, admission, twin, site and region checks PASS"
