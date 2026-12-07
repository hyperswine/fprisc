-- Owned lists on typed Core (Core.Typed.OwnedLists): the twins of a list
-- builder, of the starter that calls it and of the loop that hands the list
-- to its own next turn; the cell and the element they write in place; the
-- site that enters them; the shapes that have no twin.
import Core.Typed.Syntax
import Core.Typed.OwnedLists
import qualified Core.Typed.TrmcProof as Proof
import qualified Core.Region.Syntax as R
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Control.Monad (unless)
import Data.Functor.Const (Const(..))
import Core.Typed.Walk (mapChildrenM)

check name ok=unless ok (error name)
int=TC "Int"
bool=TC "Bool"
unit=TC "Unit"
point=TRec (RExt "x" int (RExt "y" int RNil))
list=TAp (TC "List") point
b n ty=Binder (BinderId (Namespace "lists-test") n) ("v"++show n) (Forall [] [] ty) (linShapeT [] ty)
e ty node=Expr ty (linShapeT [] ty) Generated Nothing node
ref x=e (binderType x) (Var (Local (binderId x)))
num k=e int (IntValue k)
invoke result name args=foldl (\f a->case exprType f of TFn _ ty->e ty (Apply f a);_->error "test arrow") start args
  where ty=foldr (TFn . exprType) result args
        start=e ty (Var (Global name (Forall [] [] ty)))
letIn x rhs body=e (exprType body) (Let x rhs body)
nil=e list (Construct "Nil" [])
cons x xs=e list (Construct "Cons" [x,xs])
field x name=e int (RecordField (ref x) [name])
bindP x=Pattern (binderType x) "p" (Bind x)
conP ty name subs=Pattern ty "p" (ConstructorPattern name subs)
arm q body=Alternative [q] [] body
cases x alts=e ty (MatchTail CaseMatch [x] alts (e ty (Fail "no arm")))
  where ty=case alts of Alternative _ _ body:_->exprType body;[]->error "test arms"
code name args=e list (CodeCall (CodeId name) [] args)
nodes x=x:concatMap nodes (getConst (mapChildrenM (\c->Const [c]) x))
roots body=[r | x<-nodes body,ReuseCell r _<-[exprNode x]]
names text x=text `isInfixOf` show x

builderName="$worker.trmc.b"
starterName="start"
-- the element a step builds from the old one
moved h=e point (RecordValue [("x",invoke int "+" [field h "x",num 1]),("y",field h "y")])
-- B xs root cursor: v = ELEMENT h; cell = Cons v Nil; cursor.tail := cell; B t root cell
builder element=CodeFunction (CodeId builderName) EntryCode [] [xs,root,cursor] (e list (ListBuilder (binderId root) (binderId cursor)
    (cases (ref xs)
      [arm (conP list "Nil" []) (ref root),
       arm (conP list "Cons" [bindP h,bindP t])
         (letIn t' (ref t) (letIn v (element h) (letIn cell (cons (ref v) nil)
           (letIn u (e unit (SetField (ref cursor) 1 (ref cell))) (code builderName [ref t',ref root,ref cell])))))])))
  where xs=b 0 list;root=b 1 list;cursor=b 2 list;h=b 3 point;t=b 4 list;t'=b 5 list;v=b 6 point;cell=b 7 list;u=b 8 unit
-- S xs seed: with no seed, the first cell and the builder
starter=CodeFunction (CodeId starterName) EntryCode [] [xs,seed] (cases (ref xs)
    [arm (conP list "Nil" []) (cases (ref seed) [arm (conP list "Nil" []) nil,arm (conP list "Cons" [bindP sh,bindP st]) (ref seed)]),
     arm (conP list "Cons" [bindP h,bindP t]) (cases (ref seed)
       [arm (conP list "Nil" []) (letIn t' (ref t) (letIn v (moved h) (letIn cell (cons (ref v) nil) (code builderName [ref t',ref cell,ref cell])))),
        arm (conP list "Cons" [bindP sh2,bindP st2]) (ref seed)])])
  where xs=b 10 list;seed=b 11 list;h=b 12 point;t=b 13 list;t'=b 14 list;v=b 15 point;cell=b 16 list
        sh=b 17 point;st=b 18 list;sh2=b 19 point;st2=b 20 list
-- run n ps = if n < 1 then ps else run (n - 1) NEXT
loopOf next=Function "run" [n,ps] (letIn test (invoke bool "<" [ref n,num 1]) (cases (ref test)
    [arm (conP bool "True" []) (ref ps),
     arm (conP bool "False" []) (invoke list "run" [invoke int "-" [ref n,num 1],next ps])]))
  where n=b 30 int;ps=b 31 list;test=b 32 bool
mapped ps=code starterName [ref ps,nil]
codesWith element=M.fromList [(codeId c,c) | c<-[builder element,starter]]
plan element next=ownedLists (Namespace "pass") (loopOf next) (codesWith element)

main=do
  let Just (root,codes,sites)=plan moved mapped
      Just cursorTwin=M.lookup (CodeId ("$worker.spine.cursor."++builderName)) codes
      Just mapTwin=M.lookup (CodeId ("$worker.spine.map."++starterName)) codes
      Just loopTwin=M.lookup (CodeId "$worker.spine.loop.1.run") codes
      [xs',_,_]=map binderId (codeParameters cursorTwin)
  check "the loop's call of itself is the one site" (sites==1 && names "CodeCall (CodeId \"$worker.spine.loop.1.run\")" (functionBody root))
  check "the site keeps the copying starter: the first turn builds the list" (names ("CodeCall (CodeId \""++starterName++"\")") (functionBody root))
  check "the loop twin calls itself with the starter's twin"
    (names "CodeCall (CodeId \"$worker.spine.loop.1.run\")" (codeBody loopTwin) && names "CodeCall (CodeId \"$worker.spine.map.start\")" (codeBody loopTwin)
      && not (names "Global \"run\"" (codeBody loopTwin)))
  check "the starter's twin calls the builder's twin" (names ("CodeCall (CodeId \"$worker.spine.cursor."++builderName++"\")") (codeBody mapTwin))
  check "the builder's twin calls itself" (not (names ("CodeCall (CodeId \""++builderName++"\")") (codeBody cursorTwin)))
  check "the new cell is written over the cell of the list, and the element over the old one"
    (length (roots (codeBody cursorTwin))==2 && xs' `elem` roots (codeBody cursorTwin) && length (roots (codeBody mapTwin))==2)
  check "a builder that writes over its list keeps the builder proof"
    (either (const False) (const True) (Proof.verifyBuilderFunction (codeAsFunction cursorTwin)))
  check "the loop twin's region carries the mutating bit and the list's component"
    (R.mutationBits "$loop.in.$worker.spine.loop.1.run" (Just [0,1])==Just (2^(58::Int)+2*2^(52::Int)))
  -- an element that is no product of the step: the list's elements are not its own
  check "an element handed on as it is: no twin" (maybe True (const False) (plan (\h->ref h) mapped))
  -- an element that holds the old one is new, but the old one is not written over
  let kept h=e point (RecordValue [("x",invoke int "keep" [ref h]),("y",field h "y")])
      Just (_,keptCodes,_)=plan kept mapped
      Just keptTwin=M.lookup (CodeId ("$worker.spine.cursor."++builderName)) keptCodes
  check "an old element handed to something else is not written over" (length (roots (codeBody keptTwin))==1)
  check "a loop that names its list beside the map: no twin"
    (maybe True (const False) (ownedLists (Namespace "pass")
      (let n=b 30 int;ps=b 31 list;test=b 32 bool in Function "run" [n,ps] (letIn test (invoke bool "<" [invoke int "len" [ref ps],num 1]) (cases (ref test)
        [arm (conP bool "True" []) (ref ps),
         arm (conP bool "False" []) (letIn (b 33 int) (invoke int "len" [ref ps]) (invoke list "run" [invoke int "-" [ref n,num 1],mapped ps]))])))
      (codesWith moved)))
  check "a loop that hands on a list the starter did not build: no twin" (maybe True (const False) (plan moved (\ps->ref ps)))
  check "a seed that is not Nil: no twin" (maybe True (const False) (plan moved (\ps->code starterName [ref ps,ref ps])))
  putStrLn "typed owned lists ok"
