-- Owned maps on typed Core (docs/2026-12-07-PIPELINE-STEP-6-OWNED-MAPS-PLAN.md).
--
-- A std/sortedmap threaded through a loop from an empty map has one holder for
-- every tree node: path copying shares only with the previous version, which
-- the loop gave up. The functions that take such a map get private twins
-- that write the nodes they take apart in place.
--
-- A walker (`_insGo`, `_altGo`, a copy callback specialization made): a
-- function that tests a tree parameter `t` for Leaf, and whose Node arm
-- answers tuples `(tree, d)`. Its twin `$worker.mapown.walk.NAME`:
--   * calls itself on a child of `t`;
--   * writes a Node built from `t`'s own fields over `t`;
--   * has `_balance`, `_node` and the rotations of a rebalanced result
--     inlined, their Nodes taking the cells of `t`, of the trees its own
--     calls answered, and of the Nodes taken apart from those.
module Core.Typed.OwnedMaps
  (label,Helpers,helperNames,Entry(..),entriesOf,callOf,selfCall,walkerTwinKey,walkerTwin,trieWalkerTwin,walkerContract,
   Tier(..),Twin(..),Twins,ownerTwin,ownedSites) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Contract (instantiateContract,instanceFresh,instanceSolution)
import Core.Typed.Instantiate (instantiateFunction,substituteFunction,functionVariables)
import Core.Typed.FieldWorkers (Callee(..),calleeLabel,calleeOf,nodes,failing)
import Core.Typed.Walk
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Control.Monad.State.Strict
import Control.Monad (when,guard,mzero)
import Data.List (isPrefixOf)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- The typed bodies of a map module's helpers, by name.
type Helpers=M.Map String Function

helperNames :: String -> [String]
helperNames h=[b++"@"++h | b<-["_balance","_node","_rotRight","_rotLeft","_glue","_join"]]

isMapCon :: S.Set String -> String -> Bool
isMapCon hashes n=case break (=='@') n of
  (b,'@':h)->(b=="Map" || b=="SortedMap") && S.member h hashes
  _->False

-- An entry of a closed function: the function itself, or a code entry with
-- the captures it keeps.
data Entry=Entry {entryCallee :: Callee,entryCaptures :: [Binder],entryParameters :: [Binder],entryBody :: Expr}

entriesOf :: ClosedFunction -> [Entry]
entriesOf f=Entry (DefinitionCallee (functionName root)) [] (functionParameters root) (functionBody root)
  :[Entry (CodeCallee k) (codeCaptures c) (codeParameters c) (codeBody c) | (k,c)<-M.toList (closedCode f),codeKind c==EntryCode]
  where root=closedRoot f

label :: Callee -> String
label = calleeLabel

walkerTwinKey :: Callee -> CodeId
walkerTwinKey c=CodeId ("$worker.mapown.walk."++label c)

mentions :: S.Set BinderId -> Expr -> Bool
mentions names x=any (`S.member` names) (localUses x)

kids :: Expr -> [Expr]
kids e=reverse (execState (mapChildrenM (\c->modify (c:) >> pure c) e) [])

local :: Expr -> Maybe BinderId
local x=case exprNode (unNote x) of
  Var (Local u)->Just u
  _->Nothing

-- The shape of a walker's body: the tree parameter's slot, the map
-- module, the names of the tree (the parameter and locals bound to it), the
-- children the Node pattern binds, the two arms, and the body again with
-- other arms.
data Shape=Shape {shapeSlot :: Int,shapeHash :: String,shapeTree :: BinderId,shapeNames :: S.Set BinderId,
  shapeChildren :: S.Set BinderId,shapeLeaf :: Expr,shapeNode :: Expr,shapeWith :: Expr -> Expr -> Expr}

shape :: S.Set String -> [Binder] -> Expr -> Maybe Shape
shape hashes ps=go M.empty
  where
    slots=M.fromList (zip (map binderId ps) [0..])
    go aliases e=case exprNode e of
      Note x->(\sh->sh {shapeWith=(\l n->e {exprNode=Note (shapeWith sh l n)})}) <$> go aliases x
      Let b a rest | Just u<-local a,Just t<-tree aliases u->
        (\sh->sh {shapeWith=(\l n->e {exprNode=Let b a (shapeWith sh l n)})}) <$> go (M.insert (binderId b) t aliases) rest
      MatchTail st [x] [a1,a2] k | failing k->arms aliases x a1 a2 (\b1 b2->e {exprNode=MatchTail st [x] [b1,b2] k})
      Match st [x] [a1,a2]->arms aliases x a1 a2 (\b1 b2->e {exprNode=Match st [x] [b1,b2]})
      _->Nothing
    tree aliases u | M.member u slots=Just u
                   | otherwise=M.lookup u aliases
    arms aliases x a1 a2 rebuild=do
      u<-local x
      t<-tree aliases u
      j<-M.lookup t slots
      let names=S.insert t (S.fromList [k | (k,t')<-M.toList aliases,t'==t])
          found leafAlt nodeAlt with=do
            Alternative [ql] [] leafBody<-Just leafAlt
            Alternative [qn] [] nodeBody<-Just nodeAlt
            ConstructorPattern leafName []<-Just (patNode ql)
            ConstructorPattern nodeName subs@[_,_,_,_,_]<-Just (patNode qn)
            ('L':'e':'a':'f':'@':h)<-Just leafName
            if nodeName/="Node@"++h || S.notMember h hashes || not (all plain subs) then Nothing else Just ()
            let children=S.fromList [binderId b | (i,q)<-zip [0::Int ..] subs,i==1 || i==4,Bind b<-[patNode q]]
            pure (Shape j h t names children leafBody nodeBody
              (\l n->with (Alternative [ql] [] l) (Alternative [qn] [] n)))
      case found a1 a2 rebuild of
        Just sh->Just sh
        Nothing->found a2 a1 (flip rebuild)
    plain q=case patNode q of
      Bind _->True
      Wildcard->True
      _->False

-- The tree is only tested by the walker's match, or answered whole as the
-- first field of a tuple.
usesOnly :: S.Set BinderId -> Expr -> Bool
usesOnly names e=case exprNode e of
  TupleValue (x:rest) | Just u<-local x,u `S.member` names->not (any (mentions names) rest)
  Var (Local u)->u `S.notMember` names
  ClosureValue _ cs->not (any (`S.member` names) cs)
  CodeCall _ cs xs->not (any (`S.member` names) cs) && all (usesOnly names) xs
  JoinCall _ cs xs->not (any (`S.member` names) cs) && all (usesOnly names) xs
  ReuseCell root x->root `S.notMember` names && usesOnly names x
  ListBuilder root cursor x->root `S.notMember` names && cursor `S.notMember` names && usesOnly names x
  _->all (usesOnly names) (kids e)

-- A call of the entry itself with all its arguments: its captures and
-- arguments.
selfCall :: Callee -> Int -> Expr -> Maybe ([BinderId],[Expr])
selfCall self arity e=case exprNode e of
  CodeCall k cs args | CodeCallee k==self,length args==arity->Just (cs,args)
  Apply {} | Just (callee@(DefinitionCallee _),args)<-calleeOf e,callee==self,length args==arity->Just ([],args)
  _->Nothing

-- Every reference to the entry is such a call.
selfCallsOnly :: Callee -> Int -> Expr -> Bool
selfCallsOnly self arity e
  | Just (_,args)<-selfCall self arity e=all (selfCallsOnly self arity) args
  | otherwise=case exprNode e of
      Var (Global n _)->DefinitionCallee n/=self
      ClosureValue k _->CodeCallee k/=self
      CodeCall k _ xs->CodeCallee k/=self && all (selfCallsOnly self arity) xs
      JoinCall k _ xs->CodeCallee k/=self && all (selfCallsOnly self arity) xs
      _->all (selfCallsOnly self arity) (kids e)

-- The trees a walker's own calls (or known sub-walker twins) answer: either
-- a direct Tree result (_joinRight/_joinLeft) or any Tree-typed field of a
-- returned tuple (_insGo/_remGo/_altGo/_popMin/_splitGo).
resultTrees :: Type -> (Expr -> Bool) -> Expr -> S.Set BinderId
resultTrees treeTy isSelf body=S.fromList (concatMap trees (nodes body))
  where
    results=S.fromList [binderId r | x<-nodes body,Let r a _<-[exprNode x],isSelf (unNote a)]
    held x=isSelf (unNote x) || maybe False (`S.member` results) (local x)
    tupleTrees q=case patNode q of
      TuplePattern qs->[binderId b | qi<-qs,Bind b<-[patNode qi],binderType b==treeTy]
      _->[]
    trees x=case exprNode x of
      Let r a _ | isSelf (unNote a),binderType r==treeTy->[binderId r]
      LetPattern q a _ | held a->tupleTrees q
      Match _ [a] alts | held a->concat [tupleTrees q | Alternative [q] _ _<-alts]
      MatchTail _ [a] alts _ | held a->concat [tupleTrees q | Alternative [q] _ _<-alts]
      _->[]

-- Rewrite the values an expression may end in.
mapLeavesM :: Monad m => (Expr -> m Expr) -> Expr -> m Expr
mapLeavesM f e=case exprNode e of
  Let b a rest->(\r->e {exprNode=Let b a r}) <$> mapLeavesM f rest
  LetPattern q a rest->(\r->e {exprNode=LetPattern q a r}) <$> mapLeavesM f rest
  Sequence a b->(\r->e {exprNode=Sequence a r}) <$> mapLeavesM f b
  Note x->(\r->e {exprNode=Note r}) <$> mapLeavesM f x
  If c a b->(\a' b'->e {exprNode=If c a' b'}) <$> mapLeavesM f a <*> mapLeavesM f b
  MatchTail s xs alts k->(\alts' k'->e {exprNode=MatchTail s xs alts' k'}) <$> mapM arm alts <*> mapLeavesM f k
  Match s xs alts->(\alts'->e {exprNode=Match s xs alts'}) <$> mapM arm alts
  _->f e
  where arm (Alternative qs gs x)=Alternative qs gs <$> mapLeavesM f x

type Build=StateT Int (Either String)

-- The twin of a walker, when some Node of it is written in place. `known`:
-- sub-walker twins built in an earlier round (e.g. _popMin, _joinRight,
-- _joinLeft) so inlined _glue/_join redirect into their twins.
walkerTwin :: Namespace -> TypeContext -> S.Set String -> Helpers -> Twins -> Entry -> Maybe (Either String (Int,CodeFunction))
walkerTwin (Namespace ns) types@(TypeContext linears _) hashes helpers known entry@(Entry self cs ps body)=do
  sh0<-shape hashes ps body
  let arity=length ps
      names0=shapeNames sh0
      calls0=[args | x<-nodes body,Just (_,args)<-[selfCall self arity x]]
      childArg args=case local (args!!shapeSlot sh0) of
        Just c->c `S.member` shapeChildren sh0 && not (any (mentions names0) (take (shapeSlot sh0) args++drop (shapeSlot sh0+1) args))
        Nothing->False
      -- a Node arm that answers the tree it was given, after a call of its
      -- own may have written below it, relies on the contract: the call
      -- said nothing changed
      answersTree=or [u `S.member` names0 | x<-nodes (shapeNode sh0),TupleValue (f0:_)<-[exprNode x],Just u<-[local f0]]
  if answersTree && not (walkerContract hashes entry) then Nothing else Just ()
  if null calls0 || not (usesOnly names0 (shapeLeaf sh0) && usesOnly names0 (shapeNode sh0))
     || not (selfCallsOnly self arity body) || not (all childArg calls0)
     || any (\x->maybe False (const True) (selfCall self arity x)) (nodes (shapeLeaf sh0))
    then Nothing else Just ()
  -- a copy under binders of its own, its calls of itself going to the twin
  let key=walkerTwinKey self
      space=Namespace (ns++"/ownedmap/"++label self)
      originals=cs++ps++allBinders body
      copies=[b {binderId=BinderId space i} | (i,b)<-zip [0..] originals]
      renames=M.fromList (zip (map binderId originals) (map binderId copies))
      (cs',rest)=splitAt (length cs) copies
      ps'=take arity rest
      twinCall e=case selfCall self arity e of
        Just (ids,args)->e {exprOrigin=Generated,exprNode=CodeCall key ids args}
        Nothing->e
      redirect e=twinCall (evalState (mapChildrenM (pure . redirect) e) ())
      copied=renameBinders renames (redirect body)
  sh<-shape hashes ps' copied
  let names=shapeNames sh
      t=shapeTree sh
      treeTy=binderType (ps'!!shapeSlot sh)
      h=shapeHash sh
      knownKeys=S.fromList (map twinKey (M.elems known))
      isTwinCall x=case exprNode x of
        CodeCall k _ _->k==key || S.member k knownKeys
        _->False
      redirectKnown e=case callOf e of
        Just (c,ids,args) | Just w<-M.lookup c known,length args==twinArity w->
          e {exprOrigin=Generated,exprNode=CodeCall (twinKey w) ids args}
        _->e
      redirectKnownAll e=redirectKnown (evalState (mapChildrenM (pure . redirectKnownAll) e) ())
      seeds=resultTrees treeTy isTwinCall copied
      al0=M.fromList ([(n,t) | n<-S.toList names]++[(r,r) | r<-S.toList seeds])
      (tvs,rvs)=functionVariables (Function "walker" (cs++ps) body)
      firstVar=1+maximum (0:S.toList tvs++S.toList rvs)
      gen ty node=Expr ty (linShapeT linears ty) Generated Nothing node
      nodeName="Node@"++h
      -- a Node built from the tree's own fields is written over it
      direct x=case exprNode x of
        Note y->(\y'->x {exprNode=Note y'}) <$> direct y
        Sequence a b | not (mentions names a)->(\b'->x {exprNode=Sequence a b'}) <$> direct b
        Let b a rest | not (mentions names a)->(\r->x {exprNode=Let b a r}) <$> direct rest
        Construct n fs | n==nodeName,length fs==5,not (any (mentions names) fs)->Just (gen (exprType x) (ReuseCell t x))
        _->Nothing
      inline=inlineCall (ns++"/ownedmap/"++label self) types firstVar
      helper x=case calleeOf x of
        Just (DefinitionCallee n,args) | Just g<-M.lookup n helpers,n `elem` helperNames h,length args==length (functionParameters g)->Just (g,args)
        _->Nothing
      -- the helpers of a rebalanced result, inlined: _glue/_join, _balance,
      -- rotations, and the nodes they build
      expand :: Int -> Expr -> Build Expr
      expand depth e=do
        e'<-mapChildrenM (expand depth) e
        case helper e' of
          Just (g,args) | depth>0->inline g args e'>>=expandBody (depth-1) (length args)
          _->pure e'
      -- (the arguments are expanded already: only the inlined body is left)
      expandBody depth k e
        | k>0,Let b a r<-exprNode e=(\r'->e {exprNode=Let b a r'}) <$> expandBody depth (k-1) r
        | otherwise=expand depth e
      rebalanceName n=n `elem` ["_balance@"++h,"_glue@"++h,"_join@"++h]
      anyKnownTwin x=or [S.member k knownKeys | y<-nodes x,CodeCall k _ _<-[exprNode y]]
      rewriteTree afterExprs f0=case direct f0 of
        Just f0'->pure (True,f0')
        Nothing | Just (g,_)<-helper (unNote f0),rebalanceName (functionName g)->do
          -- four deep: _glue/_join -> _balance -> rotations -> _node
          expanded0<-expand 4 (unNote f0)
          let expanded=redirectKnownAll expanded0
              al=M.union al0 (M.fromList [(r,r) | r<-S.toList (resultTrees treeTy isTwinCall expanded)])
              assigned=assignCells nodeName t al afterExprs expanded
          pure (if overTree assigned || anyKnownTwin assigned then (True,assigned) else (False,f0))
        _->pure (False,f0)
      result e=case exprNode (unNote e) of
        TupleValue [f0,f1] | not (mentions names f1)->do
          (hit,f0')<-rewriteTree [f1] f0
          pure (hit,if hit then (unNote e) {exprNode=TupleValue [f0',f1]} else e)
        TupleValue [f0,f1,f2] | not (mentions names f1)->do
          (h0,f0')<-if not (mentions names f2) then rewriteTree [f1,f2] f0 else pure (False,f0)
          if h0 then pure (True,(unNote e) {exprNode=TupleValue [f0',f1,f2]})
          else if not (mentions names f0) then do
            (h2,f2')<-rewriteTree [f0,f1] f2
            pure (h2,if h2 then (unNote e) {exprNode=TupleValue [f0,f1,f2']} else e)
          else pure (False,e)
        _ | exprType (unNote e)==treeTy->rewriteTree [] (unNote e)
        _->pure (False,e)
      overTree x=or [root `S.member` names | y<-nodes x,ReuseCell root _<-[exprNode y]]
  Just (do
    (nodeArm,changed)<-evalStateT (runStateT (mapLeavesM (\x->do
      (hit,x')<-lift (result x)
      when hit (put True)
      pure x') (shapeNode sh)) False) 0
    if not changed then Left "owned maps: nothing written in place" else
      pure (shapeSlot sh,CodeFunction key EntryCode cs' ps' (shapeWith sh (shapeLeaf sh) nodeArm)))

-- A call of `g` with these arguments, as its body under binders of its own:
-- the arguments bound to its parameters, then one entry tick.
inlineCall :: String -> TypeContext -> Int -> Function -> [Expr] -> Expr -> Build Expr
inlineCall space types@(TypeContext linears _) firstVar g args e=do
  n<-get
  put (n+1)
  let (gt,gr)=functionVariables g
      contract=CodeContract EntryCode (S.toList gt,S.toList gr) [] (map binderType (functionParameters g)) (exprType (functionBody g))
      full=foldr (TFn . exprType) (exprType e) args
      gen ty node=Expr ty (linShapeT linears ty) Generated Nothing node
  inst<-lift (instantiateContract firstVar contract [] full)
  let copy0=substituteFunction types (instanceSolution inst)
        (instantiateFunction (Namespace (space++"/"++show n)) types (instanceFresh inst) g)
      -- display names of its own: erasure spells binders by them
      spell b=b {binderName=binderName b++"$om"++show n}
      spellings=M.fromList [(binderId b,binderName (spell b)) | b<-functionParameters copy0++allBinders (functionBody copy0)]
      copy=copy0 {functionParameters=map spell (functionParameters copy0),functionBody=renameBinderNames spellings (functionBody copy0)}
      inside | null args=functionBody copy
             | otherwise=gen (exprType (functionBody copy)) (Sequence (gen (TC "Unit") EntryTick) (functionBody copy))
  pure (foldr (\(p,a) r->gen (exprType r) (Let p a r)) inside (zip (functionParameters copy) args))

-- The empty tree of a map module.
isLeaf :: Expr -> Bool
isLeaf e=case exprNode (unNote e) of
  Construct n []->"Leaf@" `isPrefixOf` n
  Var (Global n _)->"Leaf@" `isPrefixOf` n
  _->False

-- `d > 1` or `d == 2`: the walker's "nothing changed".
unchangedTest :: Expr -> Maybe BinderId
unchangedTest e=case calleeOf (unNote e) of
  Just (DefinitionCallee op,[d,k]) | Just u<-local d,IntValue v<-exprNode (unNote k),
    (base op==">" && v==1) || (base op=="==" && v==2)->Just u
  _->Nothing
  where base=takeWhile (/='@')

boolArms :: [Alternative] -> Maybe (Expr,Expr)
boolArms alts=case alts of
  [Alternative [q1] [] a,Alternative [q2] [] b]
    | ConstructorPattern "True" []<-patNode q1,ConstructorPattern "False" []<-patNode q2->Just (a,b)
    | ConstructorPattern "False" []<-patNode q1,ConstructorPattern "True" []<-patNode q2->Just (b,a)
  _->Nothing

-- The walker keeps the contract of `alter`: a result `(x, 2)` hands back
-- the tree it was given (or a Leaf), and a result that rebuilds says
-- anything but 2: a constant, or a code a branch has shown is not 2. Then
-- 2 means nothing was rebuilt anywhere below, and a caller may answer the
-- map it consumed.
walkerContract :: S.Set String -> Entry -> Bool
walkerContract hashes (Entry _ _ ps body)=case shape hashes ps body of
  Just sh->contractTails (shapeNames sh) (shapeLeaf sh) && contractTails (shapeNames sh) (shapeNode sh)
  Nothing->case trieShape hashes ps body of
    Just (names,_,_,top)->contractTails names top
    Nothing->False

contractTails :: S.Set BinderId -> Expr -> Bool
contractTails names0=tails names0 M.empty S.empty
  where
    tails names tests notTwo e=case exprNode e of
      Note x->tails names tests notTwo x
      Sequence _ b->tails names tests notTwo b
      LetPattern _ _ b->tails names tests notTwo b
      Let c a b->tails names (maybe tests (\d->M.insert (binderId c) d tests) (unchangedTest a)) notTwo b
      Match _ [x] alts | Just u<-local x,Just d<-M.lookup u tests,Just (yes,no)<-boolArms alts->
        tails names tests notTwo yes && tails names tests (S.insert d notTwo) no
      MatchTail _ [x] alts k | failing k,Just u<-local x,Just d<-M.lookup u tests,Just (yes,no)<-boolArms alts->
        tails names tests notTwo yes && tails names tests (S.insert d notTwo) no
      Match _ _ alts->and [null gs && tails names tests notTwo b | Alternative _ gs b<-alts]
      MatchTail _ _ alts k->and [null gs && tails names tests notTwo b | Alternative _ gs b<-alts] && tails names tests notTwo k
      If _ a b->tails names tests notTwo a && tails names tests notTwo b
      Fail _->True
      TupleValue [f0,f1]->case constant f1 of
        Just 2->case exprNode (unNote f0) of
          Var (Local u)->u `S.member` names
          _->isLeaf f0
        Just _->True
        Nothing->maybe False (`S.member` notTwo) (local f1)
      _->False
    constant x=case exprNode (unNote x) of
      IntValue k->Just k
      _ | Just (DefinitionCallee op,[a,b])<-calleeOf (unNote x),Just u<-constant a,Just v<-constant b->
            case takeWhile (/='@') op of
              "+"->Just (u+v)
              "-"->Just (u-v)
              "*"->Just (u*v)
              _->Nothing
      _->Nothing

-- A trie walker (std/map): a match on a tree parameter t with a Leaf
-- arm. The names of the tree, its slot, the module, and the match (under
-- the lets that only name the tree again).
trieShape :: S.Set String -> [Binder] -> Expr -> Maybe (S.Set BinderId,Int,String,Expr)
trieShape hashes ps=go S.empty
  where
    slots=M.fromList (zip (map binderId ps) [0..])
    go names e=case exprNode e of
      Note x->go names x
      Let b a rest | Just u<-local a,S.member u names || M.member u slots->
        go (S.insert (binderId b) (S.insert u names)) rest
      MatchTail _ [x] alts k | failing k->found names x alts e
      Match _ [x] alts->found names x alts e
      _->Nothing
    found names x alts e=do
      u<-local x
      let all'=S.insert u names
      -- one parameter, under one or more names
      [j]<-Just [j | n<-S.toList all',Just j<-[M.lookup n slots]]
      h:_<-Just [h | Alternative [q] [] _<-alts,ConstructorPattern ('L':'e':'a':'f':'@':h) []<-[patNode q],S.member h hashes]
      pure (all',j,h,e)

-- The twin of a trie walker. The walker reads one child of a node by
-- number (`nodeGet i t`), calls itself (or a walker that has a twin) on
-- it, and answers `(nodeWith n i t c2, d)`: a copy of t with that child
-- replaced. On an owned map t has one holder, so the twin stores into t
-- (`nodeSet i t c2`). What makes the store unobservable:
--   * the copy is the first field of a tail tuple: nothing reads t after;
--   * t is otherwise only matched, read by number, or answered whole;
--   * the child goes only to the call, and what is stored is that call's
--     tree, used once, at the number the child was read at: no subtree
--     ends up under two parents.
-- A tail tuple that builds again the constructor an arm has shown t to be,
-- from fields that do not name t, is built over t. Where t is answered
-- whole after a call, the calls keep the contract (`contractTails`): the
-- code 2 says nothing was written below.
trieWalkerTwin :: Namespace -> S.Set String -> Twins -> Entry -> Maybe (Int,Bool,CodeFunction)
trieWalkerTwin (Namespace ns) hashes known entry@(Entry self cs ps body0)=do
  (_,slot0,_,_)<-trieShape hashes ps body0
  let arity=length ps
  guard (or [True | x<-nodes body0,Var (Global "nodeWith" _)<-[exprNode x]])
  guard (selfCallsOnly self arity body0)
  -- a copy under binders of its own, its calls going to the twins
  let key=walkerTwinKey self
      space=Namespace (ns++"/ownedmap/"++label self)
      originals=cs++ps++allBinders body0
      copies=[b {binderId=BinderId space i} | (i,b)<-zip [0..] originals]
      renames=M.fromList (zip (map binderId originals) (map binderId copies))
      (cs',rest0)=splitAt (length cs) copies
      ps'=take arity rest0
      twinCall e=case selfCall self arity e of
        Just (ids,args)->e {exprOrigin=Generated,exprNode=CodeCall key ids args}
        Nothing->case callOf e of
          Just (c,ids,args) | Just w<-M.lookup c known,length args==twinArity w->
            e {exprOrigin=Generated,exprNode=CodeCall (twinKey w) ids args}
          _->e
      redirect e=twinCall (evalState (mapChildrenM (pure . redirect) e) ())
      body=renameBinders renames (redirect body0)
      treeSlots=M.insert key slot0 (M.fromList [(twinKey w,twinSlot w) | w<-M.elems known])
      contracts=M.insert key own (M.fromList [(twinKey w,twinContract w) | w<-M.elems known])
      own=walkerContract hashes entry
  (names,slot,_,_)<-trieShape hashes ps' body
  let everything=nodes body
      clean x=not (mentions names x)
      withT x=case calleeOf (unNote x) of
        Just (DefinitionCallee "nodeWith",[_,i,y,c]) | Just u<-local y,S.member u names->Just (i,c)
        _->Nothing
      getT x=case calleeOf (unNote x) of
        Just (DefinitionCallee "nodeGet",[i,y]) | Just u<-local y,S.member u names->Just i
        _->Nothing
      -- a call of a twin: its key, captures, tree argument and the others
      recursive x=case exprNode x of
        CodeCall k ids args | Just j<-M.lookup k treeSlots,j<length args->Just (k,ids,args!!j,take j args++drop (j+1) args)
        _->Nothing
      occurrences u=length [() | x<-everything,Var (Local v)<-[exprNode x],v==u]
      -- children: read by number, each handed to one call
      childIx=M.fromList [(binderId c,i) | x<-everything,Let c a _<-[exprNode x],Just i<-[getT a]]
      onChild x=case recursive x of
        Just (k,_,a,_) | Just c<-local a,M.member c childIx->Just (k,c)
        _->Nothing
      childrenOk=and [occurrences c==1 && length [() | x<-everything,Just (_,c')<-[onChild x],c'==c]==1 | c<-M.keys childIx]
      callsOk=and [isJust (onChild x) | x<-everything,isJust (recursive x)]
      -- the results of the calls and the trees taken from them
      tailOf x=case exprNode x of
        Let _ _ b->tailOf b
        Sequence _ b->tailOf b
        Note b->tailOf b
        _->x
      results=M.fromList [(binderId r,c) | x<-everything,Let r a _<-[exprNode x],Just (_,c)<-[onChild (tailOf a)]]
      first q=case patNode q of
        TuplePattern [q0,_] | Bind b<-patNode q0->[binderId b]
        _->[]
      trees=M.fromList (concat [[(c2,c) | Alternative [q] _ _<-alts,c2<-first q]
        | x<-everything,Just (a,alts)<-[scrutinized x],Just r<-[local a],Just c<-[M.lookup r results]])
      scrutinized x=case exprNode x of
        Match _ [a] alts->Just (a,alts)
        MatchTail _ [a] alts _->Just (a,alts)
        _->Nothing
      resultsOk=and [occurrences r==1 | r<-M.keys results]
      stored i c=case local c of
        Just c2 | Just child<-M.lookup c2 trees,Just i'<-M.lookup child childIx,Just a<-local i,Just b<-local i'->a==b && occurrences c2==1
        _->False
      -- a pattern on the tree binds no subtree
      plainArm x (Alternative qs gs _)=null gs && and [case patNode q of
        ConstructorPattern _ subs->and [case patNode sub of
          Bind b->binderType b/=exprType x
          Wildcard->True
          _->False | sub<-subs]
        Wildcard->True
        _->False | q<-qs]
      -- every mention of the tree is one of the allowed uses
      uses tl e=case exprNode e of
        Note x->uses tl x
        Sequence a b->uses False a && uses tl b
        Let c a b | Just u<-local a,S.member u names->S.member (binderId c) names && uses tl b
        Let _ a b->uses False a && uses tl b
        LetPattern _ a b->uses False a && uses tl b
        If c a b->uses False c && uses tl a && uses tl b
        Match _ [x] alts | Just u<-local x,S.member u names->all (plainArm x) alts && and [uses tl b | Alternative _ _ b<-alts]
        MatchTail _ [x] alts k | Just u<-local x,S.member u names->all (plainArm x) alts && and [uses tl b | Alternative _ _ b<-alts] && uses tl k
        Match _ xs alts->all (uses False) xs && and [null gs && uses tl b | Alternative _ gs b<-alts]
        MatchTail _ xs alts k->all (uses False) xs && and [null gs && uses tl b | Alternative _ gs b<-alts] && uses tl k
        TupleValue [f0,f1] | tl,Just u<-local f0,S.member u names->clean f1
        TupleValue [f0,f1] | tl,Just (i,c)<-withT f0->clean i && clean f1 && stored i c
        _ | Just i<-getT e->clean i
        _ | Just (_,ids,_,others)<-recursive e->not (any (`S.member` names) ids) && all clean others
        Var (Local u)->u `S.notMember` names
        ClosureValue _ ids->not (any (`S.member` names) ids)
        CodeCall _ ids xs->not (any (`S.member` names) ids) && all (uses False) xs
        JoinCall _ ids xs->not (any (`S.member` names) ids) && all (uses False) xs
        ReuseCell root x->root `S.notMember` names && uses False x
        ListBuilder root cursor x->root `S.notMember` names && cursor `S.notMember` names && uses False x
        _->all (uses False) (kids e)
      -- the tree answered whole after a call: the callee said, by the
      -- code, whether it wrote below
      answered called e=case exprNode e of
        Let _ a b->answered called a || answered (called || calls a) b
        LetPattern _ a b->answered called a || answered (called || calls a) b
        Sequence a b->answered called a || answered (called || calls a) b
        TupleValue (f0:_) | Just u<-local f0,S.member u names->called
        _->any (answered called) (kids e)
      calls x=any (isJust . recursive) (nodes x)
      keepers=and [M.findWithDefault False k contracts | x<-everything,Just (k,_,_,_)<-[recursive x]]
      t=binderId (ps'!!slot)
      gen ty node=Expr ty (exprShape body) Generated Nothing node
      -- the constructor the tree is known to be, built again over it
      over c n x=case exprNode x of
        Note y->(\y'->x {exprNode=Note y'}) <$> over c n y
        Sequence a b | clean a->(\b'->x {exprNode=Sequence a b'}) <$> over c n b
        Let b a r | clean a->(\r'->x {exprNode=Let b a r'}) <$> over c n r
        Construct c' fs | c'==c,length fs==n,all clean fs->Just ((gen (exprType x) (ReuseCell t x)) {exprShape=exprShape x})
        _->Nothing
      -- `nodeWith n i t c2` as `nodeSet i t c2`
      setOf x=case exprNode (unNote x) of
        Apply f3 c | Apply f2 y<-exprNode (unNote f3),Apply f1 i<-exprNode (unNote f2),Apply f0 _<-exprNode (unNote f1),
                     Var (Global "nodeWith" (Forall vs rs (TFn _ sig)))<-exprNode (unNote f0)->
          let u3=unNote f3;u2=unNote f2;u1=unNote f1
          in Just ((unNote x) {exprOrigin=Generated,exprNode=Apply (u3 {exprNode=Apply (u2 {exprNode=Apply
               (u1 {exprOrigin=Generated,exprNode=Var (Global "nodeSet" (Forall vs rs sig))}) i}) y}) c})
        _->Nothing
      rewrite :: Maybe (String,Int) -> Expr -> State Int Expr
      rewrite is e=case exprNode e of
        Note x->(\r->e {exprNode=Note r}) <$> rewrite is x
        Sequence a b->(\r->e {exprNode=Sequence a r}) <$> rewrite is b
        Let b a r->(\r'->e {exprNode=Let b a r'}) <$> rewrite is r
        LetPattern q a r->(\r'->e {exprNode=LetPattern q a r'}) <$> rewrite is r
        If c a b->(\a' b'->e {exprNode=If c a' b'}) <$> rewrite is a <*> rewrite is b
        Match st xs alts->(\alts'->e {exprNode=Match st xs alts'}) <$> mapM (arm is xs) alts
        MatchTail st xs alts k->(\alts' k'->e {exprNode=MatchTail st xs alts' k'}) <$> mapM (arm is xs) alts <*> rewrite is k
        TupleValue [f0,f1] | Just _<-withT f0,Just f0'<-setOf f0->modify (+1) >> pure e {exprNode=TupleValue [f0',f1]}
        TupleValue [f0,f1] | Just (c,n)<-is,clean f1,Just f0'<-over c n f0->modify (+1) >> pure e {exprNode=TupleValue [f0',f1]}
        _->pure e
      arm is xs (Alternative qs gs b)=Alternative qs gs <$> rewrite (case (xs,qs) of
        ([x],[q]) | Just u<-local x,S.member u names->case patNode q of
          ConstructorPattern c subs | not (null subs)->Just (c,length subs)
          _->Nothing
        _->is) b
      (twin,written)=runState (rewrite Nothing body) 0
      copiesMade=[() | x<-everything,Just _<-[withT x]]
  guard (not (null copiesMade) && childrenOk && callsOk && resultsOk && uses True body)
  guard (not (answered False body) || keepers)
  guard (written>0)
  pure (slot,own,CodeFunction key EntryCode cs' ps' twin)

data Tier=OpTier | LoopTier | EntryTier deriving (Eq,Show)
-- A twin: the slot of the tree (a walker) or of the map, the twin's code,
-- the arguments it takes, and whether a walker keeps the contract.
data Twin=Twin {twinSlot :: Int,twinKey :: CodeId,twinArity :: Int,twinContract :: Bool} deriving Show
type Twins=M.Map Callee Twin

ownerTwinKey :: Tier -> Int -> Callee -> CodeId
ownerTwinKey tier i c=CodeId ("$worker.mapown."++kind++"."++show i++"."++label c)
  where kind=case tier of OpTier->"op";LoopTier->"loop";EntryTier->"entry"

callOf :: Expr -> Maybe (Callee,[BinderId],[Expr])
callOf e=case exprNode e of
  CodeCall k cs args->Just (CodeCallee k,cs,args)
  Apply {} | Just (c,args)<-calleeOf e->Just (c,[],args)
  _->Nothing

-- Where the value of an expression goes: into something else, out as the
-- function's result, or on as the map the twin owns.
data Mode=Inside | Tail | Owned deriving Eq
-- The map on a path: untouched, taken apart by a walker (keeping the
-- contract or not), or gone (rebuilt, or handed on).
data St=Live | Consumed Bool | Rebuilt deriving (Eq,Show)

joinSt :: St -> St -> St
joinSt a b=case (a,b) of
  (Rebuilt,_)->Rebuilt
  (_,Rebuilt)->Rebuilt
  (Consumed x,Consumed y)->Consumed (x && y)
  (Consumed x,Live)->Consumed x
  (Live,Consumed y)->Consumed y
  (Live,Live)->Live

-- The twin of a function that owns the map in one of its parameters. The
-- map `x` is consumed at most once on a path, by a walker (given its tree)
-- or by another twin (given `x`); before that it is only taken apart or
-- handed on whole, after that it is not named, except as the answer where
-- a contract walker said nothing changed. A Map built after a walker ran,
-- around the tree the walker answered, is written over `x`. The map handed
-- to the loop's own call is `x` or `x` rebuilt.
ownerTwin :: Namespace -> S.Set String -> Tier -> Twins -> Twins -> Entry -> Maybe (Int,CodeFunction)
ownerTwin (Namespace ns) hashes tier walkers owners (Entry self cs ps body)
  | not reaches=Nothing
  | recursive/=(tier==LoopTier)=Nothing
  | otherwise=case [twin | (i,x)<-zip [0..] ps,Just twin<-[plan i (binderId x)]] of
      twin:_->Just twin
      []->Nothing
  where
    arity=length ps
    recursive=any (isJust . selfCall self arity) everything
    everything=nodes body
    -- a twin writes through a walker or another twin: without a call of
    -- one there is nothing to plan (asked first, it is one pass)
    reaches=any (\e->case callOf e of
      Just (c,_,_)->M.member c walkers || M.member c owners
      _->False) everything
    mapPattern q=case patNode q of
      ConstructorPattern n [_,_,q2] | isMapCon hashes n->Just q2
      _->Nothing
    plan i x=do
      let key=ownerTwinKey tier i self
          -- the names of the map
          grow xs=
            let more=S.fromList ([binderId b | e<-everything,Let b a _<-[exprNode e],Just u<-[local a],S.member u xs]
                  ++[binderId b | e<-everything,(scrutinees,alts)<-matches e,Alternative qs _ _<-alts,
                       (v,q)<-zip scrutinees qs,Just u<-[local v],S.member u xs,Bind b<-[patNode q]])
                next=S.union xs more
            in if next==xs then xs else grow next
          names=grow (S.singleton x)
          isX e=maybe False (`S.member` names) (local e)
          -- its trees: the third field of the wrapper
          treeBinders=[b | e<-everything,(scrutinees,alts)<-matches e,Alternative qs _ _<-alts,
                         (v,q)<-zip scrutinees qs,isX v,Just q2<-[mapPattern q],Bind b<-[patNode q2]]
                    ++[b | e<-everything,LetPattern q a _<-[exprNode e],isX a,Just q2<-[mapPattern q],Bind b<-[patNode q2]]
          trees=S.fromList (map binderId treeBinders)
          treeTys=S.fromList (map binderType treeBinders)
          both=S.union names trees
          clean ids=not (any (`S.member` both) ids)
          quiet e=not (mentions both e)
          walkerCall e=case callOf e of
            Just (c,caps,args) | Just w<-M.lookup c walkers,length args==twinArity w->Just (w,caps,args)
            _->Nothing
          isWalkerCall e=isJust (walkerCall (unNote e))
          -- what the walkers answered: results, their trees and codes
          results=S.fromList [binderId r | e<-everything,Let r a _<-[exprNode e],isWalkerCall a]
          held e=isWalkerCall e || maybe False (`S.member` results) (local e)
          pairs=[pr | e<-everything,(scrutinees,alts)<-matches e,Alternative qs _ _<-alts,(v,q)<-zip scrutinees qs,held v,pr<-pair q]
            ++[pr | e<-everything,LetPattern q a _<-[exprNode e],held a,pr<-pair q]
          pair q=case patNode q of
            TuplePattern [q0,q1]->[(bound q0,bound q1)]
            TuplePattern qs->[(Just (binderId b),Nothing) | qi<-qs,Bind b<-[patNode qi],S.member (binderType b) treeTys]
            _->[]
          bound q=case patNode q of
            Bind b->Just (binderId b)
            _->Nothing
          resultTreesOf=S.fromList [t | (Just t,_)<-pairs]
          codes=S.fromList [d | (_,Just d)<-pairs]
          tests=M.fromList [(binderId c,d) | e<-everything,Let c a _<-[exprNode e],Just d<-[unchangedTest a],S.member d codes]
          occurrences u=length [() | e<-everything,Var (Local v)<-[exprNode e],v==u]
          treeOk f=case exprNode (unNote f) of
            Var (Local u)->S.member u resultTreesOf
            _->isLeaf f
          branch :: [StateT (St,S.Set BinderId,Bool) Maybe a] -> StateT (St,S.Set BinderId,Bool) Maybe [a]
          branch arms=do
            (st0,o0,c0)<-get
            outs<-mapM (\arm->lift (runStateT arm (st0,o0,c0))) arms
            put (foldr1 joinSt [st | (_,(st,_,_))<-outs],S.unions [o | (_,(_,o,_))<-outs],or [c | (_,(_,_,c))<-outs])
            pure (map fst outs)
          state :: StateT (St,S.Set BinderId,Bool) Maybe St
          state=(\(st,_,_)->st) <$> get
          setState :: St -> StateT (St,S.Set BinderId,Bool) Maybe ()
          setState st=modify (\(_,o,c)->(st,o,c))
          go :: Mode -> Expr -> StateT (St,S.Set BinderId,Bool) Maybe Expr
          go mode e
            | Just (w,caps,args)<-walkerCall e=do
                st<-state
                guard (st==Live && mode/=Owned && clean caps)
                let j=twinSlot w
                tree<-lift (local (args!!j))
                guard (S.member tree trees)
                args'<-sequence [if k==j then pure a else guard (quiet a) >> go Inside a | (k,a)<-zip [0..] args]
                modify (\(_,o,_)->(Consumed (twinContract w),o,True))
                pure e {exprOrigin=Generated,exprNode=CodeCall (twinKey w) caps args'}
            | Just (c,caps,args)<-callOf e,Just w<-M.lookup c owners,length args==twinArity w=do
                (st,o,_)<-get
                let j=twinSlot w
                    arg=args!!j
                    fromX=isX arg && st==Live && clean caps
                    fromO=case local arg of
                      Just u | st==Rebuilt && S.member u o && occurrences u==1 && clean caps->Just u
                      _->Nothing
                if fromX || isJust fromO then do
                  args'<-sequence [if k==j then pure a else guard (quiet a) >> go Inside a | (k,a)<-zip [0..] args]
                  modify (\(_,o',_)->(Rebuilt,maybe o' (`S.delete` o') fromO,True))
                  pure e {exprOrigin=Generated,exprNode=CodeCall (twinKey w) caps args'}
                else ordinary mode e
            | Just (caps,args)<-selfCall self arity e=do
                guard (tier==LoopTier && clean caps)
                args'<-sequence [if k==i then go Owned a else guard (quiet a) >> go Inside a | (k,a)<-zip [0..] args]
                modify (\(_,o,_)->(Rebuilt,o,True))
                pure e {exprOrigin=Generated,exprNode=CodeCall key caps args'}
            | otherwise=ordinary mode e
          ordinary mode e=case exprNode e of
                Note a->(\a'->e {exprNode=Note a'}) <$> go mode a
                Var (Local u)
                  | S.member u names->do
                      st<-state
                      guard (st==Live && mode/=Inside)
                      pure e
                  | S.member u trees->mzero
                  | mode==Owned->do
                      (_,o,_)<-get
                      guard (S.member u o && occurrences u==1)
                      modify (\(st,o',c)->(st,S.delete u o',c))
                      pure e
                  | otherwise->pure e
                Let b a rest | isX a->do
                  st<-state
                  guard (st==Live)
                  (\r->e {exprNode=Let b a r}) <$> go mode rest
                Let b a rest->do
                  s0@(st0,o0,_)<-get
                  a'<-case runStateT (go Owned a) s0 of
                    Just (owned,(st1,o1,c1)) | st1==Rebuilt && (st0==Live || S.size o1<S.size o0)->
                      put (st1,S.insert (binderId b) o1,c1) >> pure owned
                    _->go Inside a
                  (\r->e {exprNode=Let b a' r}) <$> go mode rest
                LetPattern q a rest | isX a->do
                  st<-state
                  guard (st==Live)
                  (\r->e {exprNode=LetPattern q a r}) <$> go mode rest
                LetPattern q a rest->do
                  a'<-go Inside a
                  (\r->e {exprNode=LetPattern q a' r}) <$> go mode rest
                Sequence a b->do
                  a'<-go Inside a
                  (\b'->e {exprNode=Sequence a' b'}) <$> go mode b
                If c a b->do
                  c'<-go Inside c
                  [a',b']<-branch [go mode a,go mode b]
                  pure e {exprNode=If c' a' b'}
                Match style xs alts->do
                  xs'<-mapM scrutinee xs
                  alts'<-branch (map (arm mode xs) alts)
                  pure e {exprNode=Match style xs' alts'}
                MatchTail style xs alts k->do
                  xs'<-mapM scrutinee xs
                  outs<-branch (map (fmap Left . arm mode xs) alts++[Right <$> go mode k])
                  pure e {exprNode=MatchTail style xs' [a | Left a<-outs] (last (k:[k' | Right k'<-outs]))}
                Construct n fs | isMapCon hashes n,length fs==3->do
                  fs'<-mapM (go Inside) fs
                  st<-state
                  case st of
                    Consumed _ | treeOk (fs!!2)->do
                      setState Rebuilt
                      pure e {exprOrigin=Generated,exprNode=ReuseCell x e {exprNode=Construct n fs'}}
                    _->guard (mode/=Owned) >> pure e {exprNode=Construct n fs'}
                TupleValue fs | mode==Tail,any isX fs->do
                  fs'<-mapM (\f->if isX f then pure f else go Inside f) fs
                  st<-state
                  guard (st==Live)
                  pure e {exprNode=TupleValue fs'}
                Fail _->pure e
                Lambda {}->guard (mode/=Owned && quiet e) >> pure e
                ClosureValue _ caps->guard (mode/=Owned && clean caps) >> pure e
                CodeCall _ caps _->guard (mode/=Owned && clean caps) >> mapChildrenM (go Inside) e
                JoinCall _ caps _->guard (mode/=Owned && clean caps) >> mapChildrenM (go Inside) e
                ReuseCell root _->guard (mode/=Owned && clean [root]) >> mapChildrenM (go Inside) e
                ListBuilder root cursor _->guard (mode/=Owned && clean [root,cursor]) >> mapChildrenM (go Inside) e
                _->guard (mode/=Owned) >> mapChildrenM (go Inside) e
          scrutinee v | isX v=do
                          st<-state
                          guard (st==Live)
                          pure v
                      | otherwise=go Inside v
          -- where a contract walker said nothing changed, the map is the answer
          arm mode xs (Alternative qs gs b)=do
            guard (all quietGuard gs)
            st<-state
            let unchanged=case (xs,qs) of
                  ([v],[q]) | Just u<-local v,M.member u tests,ConstructorPattern "True" []<-patNode q->True
                  _->False
            if unchanged && st==Consumed True && isX (unNote b) && mode/=Inside
              then setState Rebuilt >> pure (Alternative qs gs b)
              else Alternative qs gs <$> go mode b
          quietGuard g=case g of
            BoolGuard c->quiet c
            PatternGuard _ c->quiet c
      (out,(_,_,changed))<-runStateT (go (if tier==OpTier then Owned else Tail) body) (Live,S.empty,False)
      guard changed
      let space=Namespace (ns++"/ownedmap/"++(\(CodeId k)->k) key)
          originals=cs++ps++allBinders out
          copies=[b {binderId=BinderId space n} | (n,b)<-zip [0..] originals]
          renames=M.fromList (zip (map binderId originals) (map binderId copies))
          (cs',rest)=splitAt (length cs) copies
      pure (i,CodeFunction key EntryCode cs' (take arity rest) (renameBinders renames out))
    matches e=case exprNode e of
      Match _ xs alts->[(xs,alts)]
      MatchTail _ xs alts _->[(xs,alts)]
      _->[]

-- The call sites that enter a twin: a call of a loop or an entry whose map
-- is an empty map of std/sortedmap (`strings`, `ints`, `empty cmp`, or a local
-- bound to one). The twin is given a wrapper of its own: the empty maps
-- are shared statics, and the twins write the wrapper they own. The
-- arguments after the map are names and literals: nothing that runs after
-- the wrapper is made can reset the pool it is made in.
ownedSites :: Namespace -> TypeContext -> S.Set String -> Helpers -> Twins -> String -> [Binder] -> Expr -> Either String (Expr,Int)
ownedSites (Namespace ns) types hashes definitions plans owner binders body
  | not called=pure (body,0)
  | otherwise=(\(out,(_,made))->(out,made)) <$> runStateT (walk body) (0,0)
  where
    -- no call of a planned twin's function: nothing to look at
    called=any (\e->case callOf e of
      Just (c,_,_)->M.member c plans
      _->False) (nodes body)
    (tvs,rvs)=functionVariables (Function "site" binders body)
    firstVar=1+maximum (0:S.toList tvs++S.toList rvs)
    lets=M.fromList [(binderId b,a) | e<-nodes body,Let b a _<-[exprNode e]]
    walk :: Expr -> StateT (Int,Int) (Either String) Expr
    walk e=do
      e'<-mapChildrenM walk e
      case callOf e' of
        Just (c,caps,args) | Just w<-M.lookup c plans,length args==twinArity w,
                             all atom (drop (twinSlot w+1) args),
                             Just start<-emptyMap (args!!twinSlot w)->do
          (n,made)<-get
          (wrapper,n')<-lift (runStateT start n)
          if fresh wrapper
            then do
              put (n',made+1)
              pure e' {exprOrigin=Generated,exprNode=CodeCall (twinKey w) caps
                [if k==twinSlot w then wrapper else a | (k,a)<-zip [0..] args]}
            else pure e'
        _->pure e'
    inline=inlineCall (ns++"/ownedmap/site/"++owner) types firstVar
    atom a=case exprNode (unNote a) of
      Var _->True
      IntValue _->True
      StringValue _->True
      _->False
    named base n=case break (=='@') n of
      (b,'@':h)->b==base && S.member h hashes
      _->False
    -- the empty map an expression names, as the body that builds it
    -- (a local is bound once, to something bound before it)
    emptyMap :: Expr -> Maybe (Build Expr)
    emptyMap e=case exprNode (unNote e) of
      Var (Local u) | Just a<-M.lookup u lets->emptyMap a
      Var (Global g _) | named "strings" g || named "ints" g,Just f<-M.lookup g definitions,null (functionParameters f)->
        Just (inline f [] (unNote e)>>=expand)
      Apply {} | Just (DefinitionCallee g,fns)<-calleeOf (unNote e),named "empty" g,Just f<-M.lookup g definitions,
                 length (functionParameters f)==length fns,and [True | x<-fns,Var (Global _ _)<-[exprNode (unNote x)]],
                 length [() | x<-fns,Var (Global _ _)<-[exprNode (unNote x)]]==length fns->
        Just (inline f fns (unNote e))
      _->Nothing
    -- `empty cmp` at the end of the body of `strings`, inlined in its turn
    expand :: Expr -> Build Expr
    expand e=case exprNode e of
      Let b a r->(\r'->e {exprNode=Let b a r'}) <$> expand r
      Sequence a r->(\r'->e {exprNode=Sequence a r'}) <$> expand r
      Note r->(\r'->e {exprNode=Note r'}) <$> expand r
      Apply {} | Just (DefinitionCallee g,fns)<-calleeOf e,named "empty" g,Just f<-M.lookup g definitions,
                 length (functionParameters f)==length fns->inline f fns e
      _->pure e
    -- a wrapper built here, around no tree
    fresh e=go M.empty e
      where
        go leaves x=case exprNode x of
          Let b a r->go (if leaf leaves a then M.insert (binderId b) () leaves else leaves) r
          Sequence _ r->go leaves r
          Note r->go leaves r
          Construct n [_,_,t] | isMapCon hashes n->leaf leaves t
          _->False
        leaf leaves t=case exprNode (unNote t) of
          Var (Local u)->M.member u leaves
          _->isLeaf t

-- Assign cells to the Nodes of an inlined rebalance (Reuse.ListSpine
-- consumeCells). `al`: the names of each cell, by root; a cell is taken by
-- a Node on a path where it is known to be a Node (a match arm), when the
-- Node's fields and nothing evaluated afterwards name it, and once.
-- Children of a taken-apart cell other than the tree's are cells of their
-- own.
assignCells :: String -> BinderId -> M.Map BinderId BinderId -> [Expr] -> Expr -> Expr
assignCells nodeName t al0 after0 e0=fst (cc al0 [t] S.empty after0 e0)
  where
    cc :: M.Map BinderId BinderId -> [BinderId] -> S.Set BinderId -> [Expr] -> Expr -> (Expr,S.Set BinderId)
    cc al known used after e=case exprNode e of
      Note x->let (x',u)=cc al known used after x in (e {exprNode=Note x'},u)
      Let b a rest->
        let al'=case local a of
              Just u | Just r<-M.lookup u al->M.insert (binderId b) r al
              _->al
            (a',u1)=cc al known used (rest:after) a
            (rest',u2)=cc al' known u1 after rest
        in (e {exprNode=Let b a' rest'},u2)
      Sequence a b->
        let (a',u1)=cc al known used (b:after) a
            (b',u2)=cc al known u1 after b
        in (e {exprNode=Sequence a' b'},u2)
      If c a b->
        let (c',u1)=cc al known used (a:b:after) c
            (a',ua)=cc al known u1 after a
            (b',ub)=cc al known u1 after b
        in (e {exprNode=If c' a' b'},S.union ua ub)
      Match st xs alts->
        let (alts',u)=arms al known used after xs alts
        in (e {exprNode=Match st xs alts'},u)
      MatchTail st xs alts k->
        let (alts',u1)=arms al known used (k:after) xs alts
            (k',u2)=cc al known used after k
        in (e {exprNode=MatchTail st xs alts' k'},S.union u1 u2)
      Construct n fs | n==nodeName,length fs==5->
        let (fs',u1)=fields al known used after fs
            namesOf r=[x | (x,r')<-M.toList al,r'==r]
            free=[r | r<-known,S.notMember r u1,
                      let ns=S.fromList (namesOf r),
                      not (any (mentions ns) fs'),not (any (mentions ns) after)]
        in case free of
             r:_->(e {exprOrigin=Generated,exprNode=ReuseCell r e {exprNode=Construct n fs'}},S.insert r u1)
             []->(e {exprNode=Construct n fs'},u1)
      Construct n fs->let (fs',u)=fields al known used after fs in (e {exprNode=Construct n fs'},u)
      TupleValue fs->let (fs',u)=fields al known used after fs in (e {exprNode=TupleValue fs'},u)
      Apply f a->
        let (f',u1)=cc al known used (a:after) f
            (a',u2)=cc al known u1 (f:after) a
        in (e {exprNode=Apply f' a'},u2)
      _->(e,used)
    -- each field with the others in view, whatever order they are written in
    fields al known used after fs=go used [] fs
      where go u done []=(reverse done,u)
            go u done (x:xs)=let (x',u1)=cc al known u (reverse done++xs++after) x in go u1 (x':done) xs
    -- the scrutinees are locals; an arm over a cell's name knows the cell
    -- is a Node, and its children are cells
    arms al known used after xs alts=
      let step (Alternative qs gs body)=
            let found=[(r,subs) | (x,q)<-zip xs qs,Just u<-[local x],Just r<-[M.lookup u al],
                                  ConstructorPattern n subs<-[patNode q],n==nodeName,length subs==5]
                known'=known++[r | (r,_)<-found,r `notElem` known]
                al'=M.union al (M.fromList [(binderId b,binderId b) | (r,subs)<-found,r/=t,
                                             (i,q)<-zip [0::Int ..] subs,i==1 || i==4,Bind b<-[patNode q]])
                (body',u)=if null gs then cc al' known' used after body else (body,used)
            in (Alternative qs gs body',u)
          done=map step alts
      in (map fst done,S.unions (used:map snd done))
