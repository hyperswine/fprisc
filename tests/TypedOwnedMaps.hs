-- Owned maps on typed Core (Core.Typed.OwnedMaps): the twin of a tree
-- walker and the cells its Nodes take, the contract of `alter`, the twins of
-- the functions that own a map, the call sites that enter them, and the
-- bits a loop twin's region carries. Every twin is checked closed code.
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.OwnedMaps
import Core.Typed.FieldWorkers (Callee(..))
import qualified Core.Region.Syntax as R
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Data.List (isInfixOf)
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
cmpT=TFn int (TFn int bool)
tree=TAp (TAp (TC "Tree@h") int) int
mapT=TAp (TAp (TC "Map@h") int) int
answer=TTupT [tree,int]
b n ty=Binder (BinderId (Namespace "owned-test") n) ("v"++show n) (Forall [] [] ty) (linShapeT [] ty)
e ty node=Expr ty (linShapeT [] ty) Generated Nothing node
ref x=e (binderType x) (Var (Local (binderId x)))
num k=e int (IntValue k)
global name ty=e ty (Var (Global name (Forall [] [] ty)))
invoke result name args=foldl (\f a->case exprType f of TFn _ ty->e ty (Apply f a);_->error "test arrow") start args
  where ty=foldr (TFn . exprType) result args
        start=global name ty
tuple xs=e (TTupT (map exprType xs)) (TupleValue xs)
letIn x rhs body=e (exprType body) (Let x rhs body)
leaf=global "Leaf@h" tree
node fs=e tree (Construct "Node@h" fs)
wrapper fs=e mapT (Construct "Map@h" fs)
bindP x=Pattern (binderType x) "p" (Bind x)
wild ty=Pattern ty "_" Wildcard
conP ty name subs=Pattern ty "p" (ConstructorPattern name subs)
arm q body=Alternative [q] [] body
cases x alts=e ty (MatchTail CaseMatch [x] alts (e ty (Fail "no arm")))
  where ty=case alts of Alternative _ _ body:_->exprType body;[]->error "test arms"
yes body=arm (conP bool "True" []) body
no body=arm (conP bool "False" []) body
pairP x y=Pattern answer "p" (TuplePattern [bindP x,bindP y])
types=TypeContext [] (M.fromList [(name,Forall [] [] (foldr TFn result fields)) | (name,fields,result)<-
  [("Leaf@h",[],tree),("Node@h",[int,tree,int,int,tree],tree),("Tip@h",[int,int],tree),("Map@h",[cmpT,int,tree],mapT),("True",[],bool),("False",[],bool)]])
space=Namespace "pass"
hashes=S.fromList ["h"]
close fn=right (evalState (closeFunction space freshName types fn) 0)
  where freshName _=do n<-get;put (n+1);pure ("closed"++show (n::Int))
entry fn=Entry (DefinitionCallee (functionName fn)) [] (functionParameters fn) (functionBody fn)
nodes x=x:concatMap nodes (getConst (mapChildrenM (\c->Const [c]) x))
roots body=[r | x<-nodes body,ReuseCell r _<-[exprNode x]]
names text x=text `isInfixOf` show x
-- a twin, added to the code of its definition and checked there
installed library fn code=right (rewriteClosed types (\root codes->pure (root,M.insert (codeId code) code codes))
  (mergeClosedLibrary library (close fn)))
noLibrary=right (codeLibrary [])

-- ins c k v t: the tree with k inserted, and 1 when k is new
walker name tailOf=Function name [c,k,v,t] (cases (ref t)
    [arm (conP tree "Leaf@h" []) (tuple [node [num 1,leaf,ref k,ref v,leaf],num 1]),
     arm (conP tree "Node@h" (map bindP [h,l,k2,v2,r])) (tailOf (c,k,v,t) (h,l,k2,v2,r))])
  where c=b 0 cmpT;k=b 1 int;v=b 2 int;t=b 3 tree
        h=b 4 int;l=b 5 tree;k2=b 6 int;v2=b 7 int;r=b 8 tree
self name (c,k,v,_) child=invoke answer name [ref c,ref k,ref v,ref child]
less (c,k,_,_) k2=e bool (Apply (e (TFn int bool) (Apply (ref c) (ref k))) (ref k2))
insTail name ps@(_,k,v,_) (h,l,k2,v2,r)=
  let test=b 9 bool;result=b 10 answer;l2=b 11 tree;a=b 12 int
  in letIn test (less ps k2) (cases (ref test)
       [yes (letIn result (self name ps l) (cases (ref result)
          [arm (pairP l2 a) (tuple [invoke tree "_balance@h" [ref l2,ref k2,ref v2,ref r],ref a])])),
        no (tuple [node [ref h,ref l,ref k,ref v,ref r],num 0])])
-- _balance l k v r: one rotation when l is a Node, the Node as given otherwise
balance=Function "_balance@h" [l,k,v,r] (cases (ref l)
    [arm (conP tree "Leaf@h" []) (node [num 1,ref l,ref k,ref v,ref r]),
     arm (conP tree "Node@h" [wild int,bindP ll,bindP lk,bindP lv,bindP lr])
       (node [num 2,ref ll,ref lk,ref lv,node [num 1,ref lr,ref k,ref v,ref r]])])
  where l=b 20 tree;k=b 21 int;v=b 22 int;r=b 23 tree
        ll=b 24 tree;lk=b 25 int;lv=b 26 int;lr=b 27 tree
helpers=M.fromList [("_balance@h",balance)]
twinOf fn=walkerTwin space types hashes helpers M.empty (entry fn)
twinWith hs known fn=walkerTwin space types hashes hs known (entry fn)

-- a trie walker (std/map): tins i v t reads child i of a node, calls
-- itself on it and answers a copy of the node with that child replaced
tip fs=e tree (Construct "Tip@h" fs)
trieWalker name answerNode=Function name [i,v,t] (cases (ref t)
    [arm (conP tree "Leaf@h" []) (tuple [tip [ref i,ref v],num 1]),
     arm (conP tree "Tip@h" [bindP k2,bindP v2]) (tuple [tip [ref k2,ref v],num 0]),
     arm (wild tree) (letIn result (letIn c (invoke tree "nodeGet" [ref i,ref t]) (invoke answer name [ref i,ref v,ref c]))
       (cases (ref result) [arm (pairP c2 a) (answerNode (i,v,t) c2 a)]))])
  where i=b 50 int;v=b 51 int;t=b 52 tree;k2=b 53 int;v2=b 54 int
        result=b 55 answer;c=b 56 tree;c2=b 57 tree;a=b 58 int
copyAt ix (_,_,t) c2=invoke tree "nodeWith" [num 16,ref ix,ref t,ref c2]
trieTwinOf fn=trieWalkerTwin space hashes M.empty (entry fn)

-- the functions that own a map m, with `insert` written out:
-- Map c n t -> (t2, a) = WALKER c i i t; REBUILD
taking walkerName m i rebuild=
  let c=b 40 cmpT;n=b 41 int;t=b 42 tree;result=b 43 answer;t2=b 44 tree;a=b 45 int
  in cases (ref m) [arm (conP mapT "Map@h" [bindP c,bindP n,bindP t])
       (letIn result (invoke answer walkerName [ref c,ref i,ref i,ref t]) (cases (ref result)
          [arm (pairP t2 a) (rebuild (c,n,t) t2 a)]))]
rebuilt (c,n,_) t2 a=wrapper [ref c,invoke int "+" [ref n,ref a],ref t2]
loopOf name inserted=Function name [i,m] (letIn test (invoke bool "<" [ref i,num 9]) (cases (ref test)
    [yes (inserted i m),no (ref m)]))
  where i=b 30 int;m=b 31 mapT;test=b 32 bool
again name i next=invoke mapT name [invoke int "+" [ref i,num 1],next]
walkers contract=M.fromList [(DefinitionCallee "ins@h",Twin 3 (walkerTwinKey (DefinitionCallee "ins@h")) 4 contract)]
ownerOf tier owners fn=ownerTwin space hashes tier (walkers False) owners (entry fn)

main=do
  -- the walker's twin
  let ins=walker "ins@h" (insTail "ins@h")
      Just (Right (slot,twin))=twinOf ins
      CodeId key=codeId twin
      t'=binderId (codeParameters twin!!3)
      written=roots (codeBody twin)
  check "a walker has a twin that takes the tree at its slot" (slot==3 && key=="$worker.mapown.walk.ins@h")
  check "the twin calls itself" (names "CodeCall (CodeId \"$worker.mapown.walk.ins@h\")" (codeBody twin) && not (names "Global \"ins@h\"" (codeBody twin)))
  check "a Node of the tree's own fields is written over the tree" (t' `elem` written)
  check "balance is inlined" (not (names "_balance@h" (codeBody twin)))
  check "its Nodes take the tree's cell and the cell of the tree the twin's call answered"
    (length written==4 && length (filter (==t') written)==3 && S.size (S.fromList written)==2)
  check "the twin is checked code of the walker" (M.member (codeId twin) (closedCode (installed noLibrary ins twin)))

  -- what keeps a walker from a twin
  let kept=walker "kept@h" (\ps@(_,_,_,t) fs->letIn (b 13 int) (invoke int "keep" [ref t]) (insTail "kept@h" ps fs))
  check "a walker that hands its tree to something else has no twin" (maybe True (const False) (twinOf kept))
  let whole=walker "whole@h" (\ps@(_,_,_,t) (h,_,k2,v2,r)->
        letIn (b 10 answer) (self "whole@h" ps t) (tuple [node [ref h,leaf,ref k2,ref v2,ref r],num 0]))
  check "a walker that calls itself on the whole tree has no twin" (maybe True (const False) (twinOf whole))
  let plain=walker "plain@h" (\ps (_,l,_,_,_)->self "plain@h" ps l)
  check "a walker that writes nothing has no twin" (maybe True (either (const True) (const False)) (twinOf plain))

  -- the contract of alter: (t, 2) hands the tree back, a rebuild says not 2
  let altTail name code ps@(_,k,v,t) (h,l,k2,v2,r)=
        let result=b 10 answer;l2=b 11 tree;d=b 12 int;same=b 14 bool
        in letIn result (self name ps l) (cases (ref result)
             [arm (pairP l2 d) (letIn same (invoke bool ">" [ref d,num 1]) (cases (ref same)
                [yes (tuple [ref t,num 2]),no (tuple [node [ref h,ref l2,ref k,ref v,ref r],code d])]))])
      alt=walker "alt@h" (altTail "alt@h" ref)
      lying=walker "lying@h" (altTail "lying@h" (const (num 2)))
  check "a walker whose rebuilds never say 2 keeps the contract" (walkerContract hashes (entry alt))
  check "a rebuild that says 2 breaks it" (not (walkerContract hashes (entry lying)))
  check "insert's walker answers no tree back and keeps no contract" (not (walkerContract hashes (entry ins)))
  check "a contract walker that answers its tree has a twin" (maybe False (either (const False) (const True)) (twinOf alt))
  check "one that breaks the contract and answers its tree has none" (maybe True (const False) (twinOf lying))

  -- a trie walker stores the child its call answered into the node
  let tins=trieWalker "tins@h" (\ps@(i,_,_) c2 a->tuple [copyAt i ps c2,ref a])
      Just (trieSlot,trieContract,trieTwin)=trieTwinOf tins
      trieBody=codeBody trieTwin
  check "a trie walker has a twin that takes the tree at its slot"
    (trieSlot==2 && codeId trieTwin==walkerTwinKey (DefinitionCallee "tins@h") && not trieContract)
  check "the copy of the node is a store into it" (names "\"nodeSet\"" trieBody && not (names "\"nodeWith\"" trieBody))
  check "the trie twin calls itself" (names "CodeCall (CodeId \"$worker.mapown.walk.tins@h\")" trieBody && not (names "Global \"tins@h\"" trieBody))
  check "a Tip built where the tree is a Tip is written over it" (roots trieBody==[binderId (codeParameters trieTwin!!2)])
  check "the trie twin is checked code of the walker" (M.member (codeId trieTwin) (closedCode (installed noLibrary tins trieTwin)))
  let elsewhere=trieWalker "tother@h" (\ps@(_,v,_) c2 a->tuple [copyAt v ps c2,ref a])
  check "a child stored at another number: no twin" (maybe True (const False) (trieTwinOf elsewhere))
  let twice=trieWalker "ttwice@h" (\ps@(i,_,_) c2 a->letIn (b 59 int) (invoke int "keep" [ref c2]) (tuple [copyAt i ps c2,ref a]))
  check "the answered tree used twice: no twin" (maybe True (const False) (trieTwinOf twice))
  let after name code=trieWalker name (\ps@(i,_,t) c2 a->let same=b 60 bool in
        letIn same (invoke bool "==" [ref a,num 2]) (cases (ref same)
          [yes (tuple [ref t,num 2]),no (tuple [copyAt i ps c2,code a])]))
      keeps=after "tkeeps@h" ref
  check "a trie walker that answers its tree after its call needs the contract"
    (maybe True (const False) (trieTwinOf (after "tlies@h" (const (num 2)))))
  check "and has a twin when it keeps it" (maybe False (\(_,contract,_)->contract) (trieTwinOf keeps))

  -- a loop that owns its map
  let loop=loopOf "go" (\i m->again "go" i (taking "ins@h" m i rebuilt))
      Just (mapSlot,loopTwin)=ownerOf LoopTier M.empty loop
      CodeId loopKey=codeId loopTwin
      m'=binderId (codeParameters loopTwin!!1)
      library=right (codeLibrary [installed noLibrary ins twin])
  check "a loop that threads a map has a twin named by the map's slot" (mapSlot==1 && loopKey=="$worker.mapown.loop.1.go")
  check "the loop twin calls the walker twin and itself"
    (names "$worker.mapown.walk.ins@h" (codeBody loopTwin) && names "CodeCall (CodeId \"$worker.mapown.loop.1.go\")" (codeBody loopTwin)
      && not (names "Global \"go\"" (codeBody loopTwin)) && not (names "Global \"ins@h\"" (codeBody loopTwin)))
  check "the Map it rebuilds is written over the map it took apart" (roots (codeBody loopTwin)==[m'])
  check "the loop twin is checked code of the loop" (M.member (codeId loopTwin) (closedCode (installed library loop loopTwin)))
  check "a loop is no operation and no entry" (maybe True (const False) (ownerOf OpTier M.empty loop) && maybe True (const False) (ownerOf EntryTier M.empty loop))

  -- what keeps a loop from a twin
  let none fn=maybe True (const False) (ownerOf LoopTier M.empty fn)
      seen=loopOf "seen" (\i m->letIn (b 33 int) (invoke int "size" [ref m]) (again "seen" i (taking "ins@h" m i rebuilt)))
      after=loopOf "after" (\i m->letIn (b 34 mapT) (taking "ins@h" m i rebuilt) (letIn (b 35 int) (invoke int "size" [ref m]) (again "after" i (ref (b 34 mapT)))))
      twice=loopOf "twice" (\i m->letIn (b 34 mapT) (taking "ins@h" m i rebuilt) (letIn (b 35 int) (invoke int "size" [ref (b 34 mapT)]) (again "twice" i (ref (b 34 mapT)))))
      stale=loopOf "stale" (\i m->again "stale" i (taking "ins@h" m i (\(c,n,t) _ _->wrapper [ref c,ref n,ref t])))
      other=loopOf "other" (\i m->again "other" i (letIn (b 34 mapT) (taking "ins@h" m i rebuilt) (global "ints@h" mapT)))
  check "a map handed to something else is not owned" (none seen)
  check "a map named after it was taken apart is not owned" (none after)
  check "a rebuilt map used twice is not handed on" (none twice)
  check "a Map around a tree the walker did not answer is not handed on" (none stale)
  check "another map is not handed on" (none other)

  -- an operation, and the loop that calls it
  let insert=Function "insert@h" [b 50 int,b 51 mapT] (taking "ins@h" (b 51 mapT) (b 50 int) rebuilt)
      Just (opSlot,opTwin)=ownerOf OpTier M.empty insert
      ops=M.fromList [(DefinitionCallee "insert@h",Twin opSlot (codeId opTwin) 2 False)]
      calling=loopOf "calling" (\i m->again "calling" i (invoke mapT "insert@h" [ref i,ref m]))
  check "an operation has a twin" (opSlot==1 && roots (codeBody opTwin)==[binderId (codeParameters opTwin!!1)])
  check "an operation that answers another map has none"
    (maybe True (const False) (ownerOf OpTier M.empty (Function "swap@h" [b 50 int,b 51 mapT]
      (letIn (b 52 mapT) (taking "ins@h" (b 51 mapT) (b 50 int) rebuilt) (global "ints@h" mapT)))))
  check "a loop that calls the operation calls its twin"
    (maybe False (\(_,code)->names "$worker.mapown.op.1.insert@h" (codeBody code)) (ownerOf LoopTier ops calling))
  check "without the operation's twin the loop has none" (maybe True (const False) (ownerOf LoopTier M.empty calling))

  -- where the walker said nothing changed, the map is the answer
  let unchanged (_,_,_) _ d m rebuild=letIn (b 46 bool) (invoke bool ">" [ref d,num 1]) (cases (ref (b 46 bool)) [yes (ref m),no rebuild])
      alter=Function "alter@h" [b 50 int,b 51 mapT] (taking "ins@h" (b 51 mapT) (b 50 int)
        (\fs t2 d->unchanged fs t2 d (b 51 mapT) (rebuilt fs t2 d)))
      under contract=ownerTwin space hashes OpTier (walkers contract) M.empty (entry alter)
  check "a contract walker lets the operation answer its map" (maybe False (const True) (under True))
  check "another walker does not" (maybe True (const False) (under False))

  -- the sites that enter a twin
  let ints=Function "ints@h" [] (wrapper [global "int@o" cmpT,num 0,leaf])
      definitions=M.fromList [("ints@h",ints)]
      plans=M.fromList [(DefinitionCallee "go",Twin 1 (codeId loopTwin) 2 False)]
      sites body=right (ownedSites space types hashes definitions plans "main" [] body)
      (entered,made)=sites (invoke mapT "go" [num 0,global "ints@h" mapT])
      local=b 60 mapT
      (viaLocal,madeLocal)=sites (letIn local (global "ints@h" mapT) (invoke mapT "go" [num 0,ref local]))
  check "a call with an empty map enters the twin" (made==1 && names "CodeCall (CodeId \"$worker.mapown.loop.1.go\")" entered)
  check "with a wrapper of its own" (case exprNode entered of
    CodeCall _ _ [_,w]->names "Construct \"Map@h\"" w && not (names "ints@h" w)
    _->False)
  check "a local bound to an empty map counts" (madeLocal==1 && names "$worker.mapown.loop.1.go" viaLocal)
  check "a map that is not empty does not" (snd (sites (invoke mapT "go" [num 0,global "config@m" mapT]))==0)
  let late=M.fromList [(DefinitionCallee "late",Twin 0 (codeId loopTwin) 2 False)]
      lateSites body=snd (right (ownedSites space types hashes definitions late "main" [] body))
  check "arguments after the map are names and literals"
    (lateSites (invoke mapT "late" [global "ints@h" mapT,num 3])==1
      && lateSites (invoke mapT "late" [global "ints@h" mapT,invoke int "work" [num 3]])==0)

  -- sorted map static reuse twins: SortedMap@h wrapper, 3-tuple _popMin + _remGo/_glue,
  -- and SortedMap.remove OpTier twin
  let smapT=TAp (TAp (TC "SortedMap@h") int) int
      smWrapper fs=e smapT (Construct "SortedMap@h" fs)
      tripleT ts=TTupT ts
      tripleP xs=Pattern (tripleT (map binderType xs)) "p" (TuplePattern (map bindP xs))
      smTypes=TypeContext [] (M.fromList [(name,Forall [] [] (foldr TFn result fields)) | (name,fields,result)<-
        [("Leaf@h",[],tree),("Node@h",[int,tree,int,int,tree],tree),("Tip@h",[int,int],tree),
         ("Map@h",[cmpT,int,tree],mapT),("SortedMap@h",[cmpT,int,tree],smapT),("True",[],bool),("False",[],bool)]])
      popMin=Function "_popMin@h" [b 70 tree] (cases (ref (b 70 tree))
        [arm (conP tree "Leaf@h" []) (tuple [num 0,num 0,leaf]),
         arm (conP tree "Node@h" [wild int,bindP (b 71 tree),bindP (b 72 int),bindP (b 73 int),bindP (b 74 tree)])
           (cases (ref (b 71 tree))
             [arm (conP tree "Leaf@h" []) (tuple [ref (b 72 int),ref (b 73 int),ref (b 74 tree)]),
              arm (wild tree)
                (letIn (b 75 (tripleT [int,int,tree])) (invoke (tripleT [int,int,tree]) "_popMin@h" [ref (b 71 tree)])
                  (cases (ref (b 75 (tripleT [int,int,tree])))
                    [arm (tripleP [b 76 int,b 77 int,b 78 tree])
                       (tuple [ref (b 76 int),ref (b 77 int),invoke tree "_balance@h" [ref (b 78 tree),ref (b 72 int),ref (b 73 int),ref (b 74 tree)]])]))])])
      Just (Right (popSlot,popTwin))=walkerTwin space smTypes hashes helpers M.empty (entry popMin)
      known0=M.fromList [(DefinitionCallee "_popMin@h",Twin popSlot (codeId popTwin) 1 False)]
      glue=Function "_glue@h" [b 80 tree,b 81 tree] (cases (ref (b 80 tree))
        [arm (conP tree "Leaf@h" []) (ref (b 81 tree)),
         arm (wild tree) (cases (ref (b 81 tree))
           [arm (conP tree "Leaf@h" []) (ref (b 80 tree)),
            arm (wild tree)
              (letIn (b 82 (tripleT [int,int,tree])) (invoke (tripleT [int,int,tree]) "_popMin@h" [ref (b 81 tree)])
                (cases (ref (b 82 (tripleT [int,int,tree])))
                  [arm (tripleP [b 83 int,b 84 int,b 85 tree])
                     (invoke tree "_balance@h" [ref (b 80 tree),ref (b 83 int),ref (b 84 int),ref (b 85 tree)])]))])])
      remHelpers=M.fromList [("_balance@h",balance),("_glue@h",glue)]
      remGo=Function "_remGo@h" [b 90 cmpT,b 91 int,b 92 tree] (cases (ref (b 92 tree))
        [arm (conP tree "Leaf@h" []) (tuple [leaf,num 0]),
         arm (conP tree "Node@h" [wild int,bindP (b 93 tree),bindP (b 94 int),bindP (b 95 int),bindP (b 96 tree)])
           (letIn (b 97 bool) (e bool (Apply (e (TFn int bool) (Apply (ref (b 90 cmpT)) (ref (b 91 int)))) (ref (b 94 int))))
             (cases (ref (b 97 bool))
               [yes (letIn (b 98 answer) (invoke answer "_remGo@h" [ref (b 90 cmpT),ref (b 91 int),ref (b 93 tree)])
                      (cases (ref (b 98 answer)) [arm (pairP (b 99 tree) (b 100 int))
                        (tuple [invoke tree "_balance@h" [ref (b 99 tree),ref (b 94 int),ref (b 95 int),ref (b 96 tree)],ref (b 100 int)])])),
                no (tuple [invoke tree "_glue@h" [ref (b 93 tree),ref (b 96 tree)],num 1])]))])
      Just (Right (remSlot,remTwin))=walkerTwin space smTypes hashes remHelpers known0 (entry remGo)
  check "popMin 3-tuple walker gets a twin" (popSlot==0 && codeId popTwin==walkerTwinKey (DefinitionCallee "_popMin@h"))
  check "_remGo inlines _glue and calls _popMin twin"
    (remSlot==2 && not (names "_glue@h" (codeBody remTwin)) && names "$worker.mapown.walk._popMin@h" (codeBody remTwin))
  let smRemove=Function "remove@h" [b 110 int,b 111 smapT]
        (cases (ref (b 111 smapT)) [arm (conP smapT "SortedMap@h" [bindP (b 112 cmpT),bindP (b 113 int),bindP (b 114 tree)])
          (letIn (b 115 answer) (invoke answer "_remGo@h" [ref (b 112 cmpT),ref (b 110 int),ref (b 114 tree)])
            (cases (ref (b 115 answer)) [arm (pairP (b 116 tree) (b 117 int))
              (smWrapper [ref (b 112 cmpT),invoke int "-" [ref (b 113 int),ref (b 117 int)],ref (b 116 tree)])]))])
      remWalkers=M.fromList [(DefinitionCallee "_remGo@h",Twin remSlot (codeId remTwin) 3 False)]
      Just (smRemSlot,smRemTwin)=ownerTwin space hashes OpTier remWalkers M.empty (entry smRemove)
  check "SortedMap.remove gets an OpTier twin reusing SortedMap@h"
    (smRemSlot==1 && roots (codeBody smRemTwin)==[binderId (codeParameters smRemTwin!!1)] && names "$worker.mapown.walk._remGo@h" (codeBody smRemTwin))

  -- the region of a loop twin
  let bit=2^(58::Int);component k=k*2^(52::Int)
  check "a loop twin's region opens with the mutating bit" (R.mutationBits "$loop.in.$worker.mapown.loop.3.inserts" Nothing==Just bit)
  check "a cycle names the component it packs the map in"
    (R.mutationBits "$loop.in.$worker.mapown.loop.3.inserts" (Just [2,3])==Just (bit+component 2)
      && R.mutationBits "$loop.cycle.$worker.mapown.loop.3.inserts" (Just [3])==Just (bit+component 63)
      && R.mutationBits "$loop.in.$worker.mapown.loop.3.inserts" (Just [0,1])==Just bit)
  check "any other loop's region is as it was" (R.mutationBits "$loop.in.inserts" (Just [3])==Nothing
    && R.mutationBits "$loop.in.$worker.mapown.walk.ins@h" Nothing==Nothing)
  putStrLn "typed owned maps: ok"
