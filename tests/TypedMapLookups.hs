-- Lookups by a known comparator on typed Core (Core.Typed.MapLookups):
-- which walker calls get the run-time test and which comparator they test
-- for, the candidates an artifact's empty maps give, and that every result
-- is checked closed code.
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.MapLookups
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
str=TC "String"
int=TC "Int"
ordering=TC "Ordering@o"
cmpOf t=TFn t (TFn t ordering)
tree k=TAp (TAp (TC "Tree@h") k) int
mapOf k=TAp (TAp (TC "Map@h") k) int
option=TAp (TC "Option@p") int
b n ty=Binder (BinderId (Namespace "lookups-test") n) ("v"++show n) (Forall [] [] ty) (linShapeT [] ty)
e ty node=Expr ty (linShapeT [] ty) Generated Nothing node
ref x=e (binderType x) (Var (Local (binderId x)))
global name ty=e ty (Var (Global name (Forall [] [] ty)))
invoke result name args=foldl (\f a->case exprType f of TFn _ ty->e ty (Apply f a);_->error "test arrow") start args
  where ty=foldr (TFn . exprType) result args
        start=e ty (Var (Global name (Forall [] [] ty)))
types=TypeContext [] M.empty
space=Namespace "pass"
close fn=right (evalState (closeFunction space freshName types fn) 0)
  where freshName _=do n<-get;put (n+1);pure ("closed"++show (n::Int))
hashes=S.fromList ["h"]
scheme ty=Forall [] [] ty
stringCmp=M.fromList [("string@o",scheme (cmpOf str))]
otherCmp=M.fromList [("compare@s",scheme (cmpOf str))]
intCmp=M.fromList [("int@o",scheme (cmpOf int))]
rewrite visible f=right (mapLookupsClosed types hashes visible f)
body f=functionBody (closedRoot f)
names text x=text `isInfixOf` show x
-- the branches of the test the pass wrote
tested f=case exprNode (body f) of
  If test fast slow->Just (test,fast,slow)
  _->Nothing

main=do
  -- look c k t = _getGo@h c k t, on String keys
  let c=b 0 (cmpOf str);k=b 1 str;t=b 2 (tree str)
      lookFn=close (Function "look" [c,k,t] (invoke option "_getGo@h" [ref c,ref k,ref t]))
      (looked,n)=rewrite [stringCmp] lookFn
  check "a walker call with a local comparator gets the test" (n==1)
  check "the test asks whether the comparator is the candidate"
    (maybe False (\(test,_,_)->names "$fnIs" test && names "string@o" test) (tested looked))
  check "the passing branch walks with the candidate"
    (maybe False (\(_,fast,_)->names "_getGo@h" fast && names "string@o" fast && not (names "BinderId (Namespace \"lookups-test\") 0" fast)) (tested looked))
  check "the other branch is the call as written"
    (maybe False (\(_,_,slow)->names "_getGo@h" slow && not (names "string@o" slow)) (tested looked))
  -- getOrGo's comparator is its second parameter; memberGo answers a Bool
  let d=b 3 int;c2=b 4 (cmpOf str);k2=b 5 str;t2=b 6 (tree str)
      orFn=close (Function "or" [d,c2,k2,t2] (invoke int "_getOrGo@h" [ref d,ref c2,ref k2,ref t2]))
      (ored,orN)=rewrite [stringCmp] orFn
  check "getOrGo gets the test at its comparator" (orN==1 && maybe False (\(test,_,_)->names "string@o" test) (tested ored))
  let c3=b 7 (cmpOf int);k3=b 8 int;t3=b 9 (tree int)
      memberFn=close (Function "member" [c3,k3,t3] (invoke (TC "Bool") "_memberGo@h" [ref c3,ref k3,ref t3]))
  check "memberGo gets the test" (snd (rewrite [intCmp] memberFn)==1)
  -- the candidate must have the comparator's type: none of Int for String keys
  check "a candidate of another type is no candidate" (snd (rewrite [intCmp] lookFn)==0)
  -- a comparator of a polymorphic function: the candidate's type is not its
  let a=TV 1;pc=b 10 (cmpOf a);pk=b 11 a;pt=b 12 (TAp (TAp (TC "Tree@h") a) int)
      polyFn=close (Function "poly" [pc,pk,pt] (invoke option "_getGo@h" [ref pc,ref pk,ref pt]))
  check "a polymorphic comparator is left alone" (snd (rewrite [stringCmp] polyFn)==0)
  -- two candidates of the type in the first rank that has one: no test;
  -- the first rank decides when it has one
  check "two candidates of the type are ambiguous" (snd (rewrite [M.union stringCmp otherCmp] lookFn)==0)
  check "the second rank serves when the first has none" (snd (rewrite [intCmp,stringCmp] lookFn)==1)
  let (ranked,_)=rewrite [stringCmp,otherCmp] lookFn
  check "the first rank wins" (maybe False (\(test,_,_)->names "string@o" test && not (names "compare@s" test)) (tested ranked))
  -- an argument that is not a name or a literal would be evaluated in both
  -- branches' code: the call is left alone
  let c4=b 13 (cmpOf str);k4=b 14 str;t4=b 15 (tree str)
      heavyFn=close (Function "heavy" [c4,k4,t4] (invoke option "_getGo@h" [ref c4,invoke str "trim" [ref k4],ref t4]))
  check "an argument with work in it keeps the call" (snd (rewrite [stringCmp] heavyFn)==0)
  -- a comparator already known, a partial call, another module's walker
  let k5=b 16 str;t5=b 17 (tree str)
      knownFn=close (Function "known" [k5,t5] (invoke option "_getGo@h" [global "string@o" (cmpOf str),ref k5,ref t5]))
  check "a known comparator needs no test" (snd (rewrite [stringCmp] knownFn)==0)
  let c6=b 18 (cmpOf str)
      partialFn=close (Function "partial" [c6] (invoke (TFn str (TFn (tree str) option)) "_getGo@h" [ref c6]))
  check "a partial call keeps its comparator" (snd (rewrite [stringCmp] partialFn)==0)
  let c7=b 19 (cmpOf str);k7=b 20 str;t7=b 21 (tree str)
      otherFn=close (Function "other" [c7,k7,t7] (invoke option "_getGo@x" [ref c7,ref k7,ref t7]))
  check "another module's _getGo is not std/sortedmap's" (snd (rewrite [stringCmp] otherFn)==0)
  check "no candidates, no change" (snd (rewrite [M.empty,M.empty] lookFn)==0)

  -- the candidates
  let arities=M.fromList [("string@o",2),("int@o",2),("compare@s",2),("reverse@o",2),("cmpValue@u",0)]
      leaf k'=e (tree k') (Construct "Leaf@h" [])
      built cmp k'=e (mapOf k') (Construct "Map@h" [cmp,e int (IntValue 0),leaf k'])
      strings=e (mapOf str) (Match (FunctionMatch "strings@h") [] [Alternative [] []
        (invoke (mapOf str) "empty@h" [global "string@o" (cmpOf str)])])
      roots=M.fromList [("strings@h",strings)]
      candidates fs=comparatorCandidates hashes (S.fromList ["Map@h"]) (`M.lookup` arities) roots fs
      rank1 fs=M.keys (fst (candidates fs))
      rank2 fs=M.keys (snd (candidates fs))
      -- Map.strings, named
      named=global "strings@h" (mapOf str)
  check "Map.strings names Ord.string" (rank1 [[named]]==["string@o"] && null (rank2 [[named]]))
  -- empty applied to a global: the first rank
  let emptyCall=invoke (mapOf int) "empty@h" [global "int@o" (cmpOf int)]
  check "empty applied to a global is named" (rank1 [[emptyCall]]==["int@o"])
  -- fromList applied to a global: the second rank
  let kvs=b 22 (TAp (TC "List") (TTupT [str,int]))
      fromCall=invoke (mapOf str) "fromList@h" [global "compare@s" (cmpOf str),ref kvs]
  check "fromList applied to a global is the second rank" (null (rank1 [[fromCall]]) && rank2 [[fromCall]]==["compare@s"])
  -- an inlined empty: a Map built over a local let-bound to a global
  let x=b 23 (cmpOf str)
      letBuilt=e (mapOf str) (Let x (global "string@o" (cmpOf str)) (built (ref x) str))
  check "a Map built over a let-bound global is the second rank" (null (rank1 [[letBuilt]]) && rank2 [[letBuilt]]==["string@o"])
  -- an inlined clause function: its parameter bound by the match
  let p=b 24 (cmpOf int)
      clauseBuilt=e (mapOf int) (Match (FunctionMatch "empty") [global "int@o" (cmpOf int)]
        [Alternative [Pattern (cmpOf int) "cmp" (Bind p)] [] (built (ref p) int)])
  check "a clause parameter bound to a global is read through" (rank2 [[clauseBuilt]]==["int@o"])
  -- a comparator that is not a global function gives no candidate
  let reversed=invoke (mapOf int) "empty@h" [invoke (cmpOf int) "reverse@o" [global "int@o" (cmpOf int)]]
      value=invoke (mapOf int) "empty@h" [global "cmpValue@u" (cmpOf int)]
  check "a closure comparator is no candidate" (M.null (fst (candidates [[reversed]])) && M.null (snd (candidates [[reversed]])))
  check "a global value is no candidate" (M.null (fst (candidates [[value]])))
  -- a binding seen in one function does not resolve a name in another
  let y=b 25 (cmpOf str)
      elsewhere=e (mapOf str) (Let y (global "string@o" (cmpOf str)) (e int (IntValue 0)))
      usesY=built (ref y) str
  check "bindings are read per function" (null (rank2 [[elsewhere],[usesY]]) && rank2 [[elsewhere,usesY]]==["string@o"])
  -- the walk also says whether a function names one of std/sortedmap's walkers:
  -- the rewrite looks at no other function
  let walks f=(\(_,_,w)->w) (scanFunction hashes (S.fromList ["Map@h"]) (`M.lookup` arities) roots [body f])
  check "a function calling _getGo names a walker" (walks lookFn && walks memberFn)
  check "another module's _getGo is no walker" (not (walks otherFn))
  check "a function with no walker call names none"
    (not ((\(_,_,w)->w) (scanFunction hashes (S.fromList ["Map@h"]) (`M.lookup` arities) roots [emptyCall,fromCall])))
  -- std/sortedmap known by its definitions
  check "std/sortedmap is known by _insGo and _balance"
    (stdMapHashes (S.fromList ["_insGo@h","_balance@h","_insGo@x","_getGo@y"])==S.fromList ["h"])
  check "std/sortedmap's own definitions and clones"
    (originalOfMap hashes "_getGo@h" && not (originalOfMap hashes "$typed.mono._getGo@h.1")
      && ownedByMap hashes "$typed.mono._getGo@h.1" && not (ownedByMap hashes "look"))
  putStrLn "TypedMapLookups: ok"
