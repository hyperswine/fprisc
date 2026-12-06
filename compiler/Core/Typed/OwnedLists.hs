-- Owned lists on typed Core: a list that a loop maps over and hands to its
-- own next turn is written in place.
--
--     run n ps = if n <= 0 then ps else run (n - 1) (List.map move ps)
--
-- After inlining and TRMC, `List.map move` is a starter `S xs seed` and a
-- list builder `B xs root cursor` (Core.Typed.Trmc), both code of `run`:
--
--     S xs seed = case xs of
--         Nil -> case seed of Nil -> Nil | ..
--       | Cons h t -> case seed of
--             Nil -> v = ELEMENT h; cell = Cons v Nil; B t cell cell
--           | ..
--     B xs root cursor = case xs of
--         Nil -> root
--       | Cons h t -> v = ELEMENT h; cell = Cons v Nil; cursor.tail := cell; B t root cell
--
-- With the seed `Nil`, S answers cells and elements it built itself: a list
-- nothing else holds, whose elements nothing else holds. The loop's next
-- turn is the only reader of that list, so it may take each cell apart for
-- good. Three twins, private code of the same function:
--
--   * `$worker.spine.cursor.B`: the builder; its new cell is written over
--     the cell of `xs` it has just read, and its new element over the old
--     one when that is a record or tuple of the same closed type that the
--     step only reads by field;
--   * `$worker.spine.map.S`: the starter, the same for its first cell;
--   * `$worker.spine.loop.I.L`: the loop, when every call of itself hands
--     `S p Nil` for its list parameter `p` (slot I) and does not name `p`
--     otherwise on the way; it calls the starter's twin.
--
-- A site is a call of the loop whose list argument is `S _ Nil`: the list
-- is new. The loop's own call of itself is one, so the first turn copies
-- and every later turn writes in place.
--
-- What makes the stores unobservable (the erased Reuse.ListSpine rules):
--   * the cell: the step has read the head and the tail of `xs` before it
--     builds the cell, and names `xs` nowhere else;
--   * the element: the old element is only read by field, before the new
--     one is built, and is not named after it; it is in no other list
--     (the elements of an owned list are the starter's own);
--   * nothing the step evaluates names the list, the tail, the root or the
--     cursor.
-- The stage runs before regions: a twin loop's region carries the mutating
-- bit (Core.Region.Syntax.mutationBits), and no call region goes around a
-- call of a twin (ReceiveTurns).
--
-- Not ported from the erased pass, because nothing measured uses them:
-- accumulator traversals (`revOnto`), builders whose elements are moved
-- rather than built, loops and sites outside the function that holds the
-- builder.
module Core.Typed.OwnedLists (ownedLists) where
import Core.Typed.Syntax
import Core.Typed.Walk
import Core.Typed.FieldWorkers (Callee(..),nodes,unNote,failing)
import Core.Typed.OwnedMaps (Entry(..),label,callOf,selfCall)
import Core.Identity
import Type.Substitution (variables)
import Control.Monad (guard)
import Data.Functor.Identity (runIdentity)
import Data.List (isPrefixOf,elemIndex)
import Data.Maybe (isJust,listToMaybe)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

local :: Expr -> Maybe BinderId
local x=case exprNode (unNote x) of
  Var (Local u)->Just u
  _->Nothing

mentions :: S.Set BinderId -> Expr -> Bool
mentions names x=any (`S.member` names) (localUses x)

isNil :: Expr -> Bool
isNil e=case exprNode (unNote e) of
  Construct "Nil" []->True
  Var (Global "Nil" _)->True
  _->False

-- How often an expression names a local, bound in it or not.
occurrences :: BinderId -> Expr -> Int
occurrences u e=length [() | x<-nodes e,v<-named x,v==u]
  where
    named x=case exprNode x of
      Var (Local v)->[v]
      CodeCall _ caps _->caps
      JoinCall _ caps _->caps
      ClosureValue _ caps->caps
      ReuseCell r _->[r]
      ListBuilder r c _->[r,c]
      _->[]

everywhere :: (Expr -> Expr) -> Expr -> Expr
everywhere f e=f (runIdentity (mapChildrenM (pure . everywhere f) e))

-- A twin's code: the body under binders of its own.
twinCode :: String -> CodeId -> [Binder] -> [Binder] -> Expr -> CodeFunction
twinCode ns key@(CodeId k) cs ps body=
  let space=Namespace (ns++"/ownedlist/"++k)
      originals=cs++ps++allBinders body
      copies=[b {binderId=BinderId space i} | (i,b)<-zip [0..] originals]
      renames=M.fromList (zip (map binderId originals) (map binderId copies))
      (cs',rest)=splitAt (length cs) copies
  in CodeFunction key EntryCode cs' (take (length ps) rest) (renameBinders renames body)

-- A match on a list: the list, the Nil arm, the binders of the Cons arm
-- and its body, and the match again with other arms.
listMatch :: Expr -> Maybe (Expr,Expr,Binder,Binder,Expr,Expr -> Expr -> Expr)
listMatch e=case exprNode e of
  Note x->(\(s,a,h,t,b,with)->(s,a,h,t,b,\a' b'->e {exprNode=Note (with a' b')})) <$> listMatch x
  MatchTail st [x] [a1,a2] k | failing k->arms x a1 a2 (\b1 b2->e {exprNode=MatchTail st [x] [b1,b2] k})
  Match st [x] [a1,a2]->arms x a1 a2 (\b1 b2->e {exprNode=Match st [x] [b1,b2]})
  _->Nothing
  where
    arms x a1 a2 rebuild=case found a1 a2 of
      Just (nilBody,h,t,consBody,with)->Just (x,nilBody,h,t,consBody,\a b->uncurry rebuild (with a b))
      Nothing->case found a2 a1 of
        Just (nilBody,h,t,consBody,with)->Just (x,nilBody,h,t,consBody,\a b->uncurry (flip rebuild) (with a b))
        Nothing->Nothing
    found nilAlt consAlt=do
      Alternative [qn] [] nilBody<-Just nilAlt
      Alternative [qc] [] consBody<-Just consAlt
      ConstructorPattern "Nil" []<-Just (patNode qn)
      ConstructorPattern "Cons" [qh,qt]<-Just (patNode qc)
      Bind h<-Just (patNode qh)
      Bind t<-Just (patNode qt)
      pure (nilBody,h,t,consBody,\a b->(Alternative [qn] [] a,Alternative [qc] [] b))

-- The arm of a match on `seed` that runs when it is Nil, and the match
-- again with another such arm.
nilArm :: BinderId -> Expr -> Maybe (Expr,Expr -> Expr)
nilArm seed e=case exprNode e of
  Note x->(\(a,with)->(a,\a'->e {exprNode=Note (with a')})) <$> nilArm seed x
  Sequence a b | not (mentions (S.singleton seed) a)->(\(x,with)->(x,\x'->e {exprNode=Sequence a (with x')})) <$> nilArm seed b
  MatchTail st [x] alts k | local x==Just seed->pick alts (\alts'->e {exprNode=MatchTail st [x] alts' k})
  Match st [x] alts | local x==Just seed->pick alts (\alts'->e {exprNode=Match st [x] alts'})
  _->Nothing
  where
    pick alts rebuild=listToMaybe [(body,\b->rebuild (before++Alternative [q] [] b:after))
      | i<-[0..length alts-1],let (before,rest)=splitAt i alts,Alternative [q] [] body:after<-[rest],
        ConstructorPattern "Nil" []<-[patNode q]]

-- What an expression answers, after what it runs first.
answer :: Expr -> Expr
answer e=case exprNode e of
  Note x->answer x
  Sequence _ b->answer b
  _->e

-- The result of an expression is a product it builds.
produces :: Expr -> Bool
produces e=case exprNode e of
  Note x->produces x
  Sequence _ b->produces b
  Let b a rest | answers (binderId b) rest->produces a
  Let _ _ rest->produces rest
  LetPattern _ _ rest->produces rest
  RecordValue (_:_)->True
  TupleValue (_:_)->True
  Construct _ (_:_)->True
  _->False

-- The expression only hands on this local.
answers :: BinderId -> Expr -> Bool
answers u e=case exprNode e of
  Note x->answers u x
  Sequence a b->occurrences u a==0 && answers u b
  Var (Local v)->v==u
  _->False

-- The product an expression builds, written over the old element `h`: a
-- record or tuple of h's own closed type, with nothing after it.
overElement :: Binder -> Expr -> Maybe Expr
overElement h e=case exprNode e of
  Note x->(\x'->e {exprNode=Note x'}) <$> overElement h x
  Sequence a b->(\b'->e {exprNode=Sequence a b'}) <$> overElement h b
  Let b a rest | answers (binderId b) rest->(\a'->e {exprNode=Let b a' rest}) <$> overElement h a
  Let b a rest->(\r->e {exprNode=Let b a r}) <$> overElement h rest
  LetPattern q a rest->(\r->e {exprNode=LetPattern q a r}) <$> overElement h rest
  RecordValue (_:_) | fits->Just e {exprOrigin=Generated,exprNode=ReuseCell (binderId h) e}
  TupleValue (_:_) | fits->Just e {exprOrigin=Generated,exprNode=ReuseCell (binderId h) e}
  _->Nothing
  where fits=exprType e==binderType h && variables (exprType e)==(S.empty,S.empty)

-- One step of a map over `xs`, the Cons arm: lets up to the new cell
-- `cell = Cons v Nil`, then what `finish` makes of the rest (given the
-- names of the tail, and the cell). The cell is written over the cell of
-- `xs`, and the element over the old one where it may be. `v` is a product
-- the step builds from the old element, held by the cell alone.
cellStep :: BinderId -> Binder -> Binder -> S.Set BinderId -> (S.Set BinderId -> Binder -> Expr -> Maybe Expr) -> Expr -> Maybe Expr
cellStep xs h t others finish arm=fst <$> go (S.singleton (binderId t)) S.empty arm
  where
    hid=binderId h
    -- the old element is only read by field
    fieldReads=length [() | x<-nodes arm,RecordField y _<-[exprNode x],local y==Just hid]
    readOnly=occurrences hid arm==fieldReads
    clean tails x=not (mentions (S.insert xs (tails `S.union` others)) x)
    go tails products e=case exprNode e of
      Note x->(\(x',v)->(e {exprNode=Note x'},v)) <$> go tails products x
      Sequence a b | clean tails a->(\(b',v)->(e {exprNode=Sequence a b'},v)) <$> go tails products b
      Let k a rest | Just u<-local a,S.member u tails->
        (\(r,v)->(e {exprNode=Let k a r},v)) <$> go (S.insert (binderId k) tails) products rest
      Let cell a rest | Construct "Cons" [v,end]<-exprNode (unNote a),isNil end->do
        vid<-local v
        guard (S.member vid products && occurrences vid arm==1)
        rest'<-finish tails cell rest
        let consumed=(unNote a) {exprOrigin=Generated,exprNode=ReuseCell xs (unNote a)}
        pure (e {exprNode=Let cell consumed rest'},vid)
      Let k a rest | clean tails a->do
        let built=produces a && mentions (S.singleton hid) a
        (rest',vid)<-go tails (if built then S.insert (binderId k) products else products) rest
        let over=if vid==binderId k && readOnly && not (mentions (S.singleton hid) rest) then overElement h a else Nothing
        pure (e {exprNode=Let k (maybe a id over) rest'},vid)
      LetPattern q a rest | clean tails a->(\(r,v)->(e {exprNode=LetPattern q a r},v)) <$> go tails products rest
      _->Nothing

-- A builder's twin: the slots of the list, the root and the cursor, and
-- the code.
data Builder=Builder {builderList :: Int,builderRoot :: Int,builderCursor :: Int,builderKey :: CodeId,builderCode :: CodeFunction}

builderTwin :: String -> Entry -> Maybe Builder
builderTwin ns (Entry self cs ps body)=do
  guard (null cs)
  ListBuilder r c inner<-Just (exprNode whole)
  (x,nilBody,h,t,consBody,rebuild)<-listMatch inner
  xs<-local x
  slot<-elemIndex xs ids
  ri<-elemIndex r ids
  ci<-elemIndex c ids
  guard (xs/=r && xs/=c)
  let finish tails _ rest=do
        [args]<-Just [args | n<-nodes rest,Just (_,args)<-[selfCall self arity n]]
        u<-local (args!!slot)
        guard (S.member u tails)
        guard (sum [occurrences v rest | v<-S.toList tails]==1)
        guard (not (mentions (S.fromList [xs,binderId h]) rest))
        pure (everywhere retarget rest)
      retarget n=case exprNode n of
        CodeCall k caps args | CodeCallee k==self->n {exprNode=CodeCall key caps args}
        _->n
  consBody'<-cellStep xs h t (S.fromList [r,c]) finish consBody
  pure (Builder slot ri ci key (twinCode ns key [] ps whole {exprNode=ListBuilder r c (rebuild nilBody consBody')}))
  where
    whole=unNote body
    ids=map binderId ps
    arity=length ps
    key=CodeId ("$worker.spine.cursor."++label self)

-- A starter's twin: the slots of the list and of the seed, and the code.
data Starter=Starter {starterList :: Int,starterSeed :: Int,starterKey :: CodeId,starterCode :: CodeFunction}

starterTwin :: String -> M.Map CodeId Builder -> Entry -> Maybe Starter
starterTwin ns builders (Entry self cs ps body)=do
  guard (null cs)
  (x,nilBody,h,t,consBody,rebuild)<-listMatch body
  xs<-local x
  ls<-elemIndex xs ids
  [(ss,seed)]<-Just [(i,u) | (i,u)<-zip [0..] ids,i/=ls]
  -- no list, no seed: Nil
  (ended,_)<-nilArm seed nilBody
  guard (isNil (answer ended))
  (arm,put)<-nilArm seed consBody
  let finish tails cell rest=case exprNode (unNote rest) of
        CodeCall k [] args | Just b<-M.lookup k builders,length args==length (codeParameters (builderCode b))->do
          u<-local (args!!builderList b)
          guard (S.member u tails)
          guard (local (args!!builderRoot b)==Just (binderId cell) && local (args!!builderCursor b)==Just (binderId cell))
          guard (sum [occurrences v rest | v<-S.toList tails]==1 && occurrences (binderId cell) rest==2)
          guard (not (mentions (S.fromList [xs,binderId h]) rest))
          pure (unNote rest) {exprNode=CodeCall (builderKey b) [] args}
        _->Nothing
  arm'<-cellStep xs h t (S.singleton seed) finish arm
  pure (Starter ls ss key (twinCode ns key [] ps (rebuild nilBody (put arm'))))
  where
    ids=map binderId ps
    key=CodeId ("$worker.spine.map."++label self)

-- A call `S list Nil` of a starter, after what runs first; the list, and
-- the call again with another callee.
starterCall :: M.Map CodeId Starter -> Expr -> Maybe (Expr,Starter,Expr)
starterCall starters=go S.empty
  where
    go nils e=case exprNode e of
      Note x->(\(l,s,x')->(l,s,e {exprNode=Note x'})) <$> go nils x
      Sequence a b->(\(l,s,b')->(l,s,e {exprNode=Sequence a b'})) <$> go nils b
      Let b a rest | isNil a->(\(l,s,r)->(l,s,e {exprNode=Let b a r})) <$> go (S.insert (binderId b) nils) rest
      CodeCall k [] args | Just s<-M.lookup k starters,length args==2,
        let seed=args!!starterSeed s,isNil seed || maybe False (`S.member` nils) (local seed)->
          Just (args!!starterList s,s,e {exprNode=CodeCall (starterKey s) [] args})
      _->Nothing

-- A loop's twin: the slot of its list, and the code. Every call of itself
-- is a tail call that hands `S p Nil` for the list parameter `p`, and
-- nothing else on the way to one names `p`.
loopTwin :: String -> M.Map CodeId Starter -> Entry -> Maybe (Int,CodeId,CodeFunction)
loopTwin ns starters (Entry self cs ps body)
  | not (hasSelf body)=Nothing
  | otherwise=listToMaybe [(i,key i,twinCode ns (key i) cs ps out) | (i,p)<-zip [0..] ps,Just out<-[walk (binderId p) i body]]
  where
    arity=length ps
    key i=CodeId ("$worker.spine.loop."++show i++"."++label self)
    hasSelf e=any (isJust . selfCall self arity) (nodes e)
    walk p i=go
      where
        quiet a=not (mentions (S.singleton p) a) && not (hasSelf a)
        go e
          | not (hasSelf e)=Just e
          | Just (caps,args)<-selfCall self arity e=do
              (list,_,arg')<-starterCall starters (args!!i)
              guard (local list==Just p && occurrences p (args!!i)==1)
              guard (all quiet (take i args++drop (i+1) args))
              guard (not (any (hasSelf) [args!!i]))
              pure e {exprNode=CodeCall (key i) caps (take i args++arg':drop (i+1) args)}
          | otherwise=case exprNode e of
              Note x->(\x'->e {exprNode=Note x'}) <$> go x
              Sequence a b | quiet a->(\b'->e {exprNode=Sequence a b'}) <$> go b
              Let b a rest | quiet a->(\r->e {exprNode=Let b a r}) <$> go rest
              LetPattern q a rest | quiet a->(\r->e {exprNode=LetPattern q a r}) <$> go rest
              If c y n | quiet c->(\y' n'->e {exprNode=If c y' n'}) <$> go y <*> go n
              Match st xs alts | all quiet xs->(\alts'->e {exprNode=Match st xs alts'}) <$> mapM alt alts
              MatchTail st xs alts k | all quiet xs->(\alts' k'->e {exprNode=MatchTail st xs alts' k'}) <$> mapM alt alts <*> go k
              _->Nothing
        alt (Alternative qs gs b)=do
          guard (all (\g->case g of BoolGuard c->quiet c;PatternGuard _ c->quiet c) gs)
          Alternative qs gs <$> go b

-- The twins of one closed function (its root and its code) and the sites
-- that enter them: the root with the sites, the code added or changed, and
-- the sites made.
ownedLists :: Namespace -> Function -> M.Map CodeId CodeFunction -> Maybe (Function,M.Map CodeId CodeFunction,Int)
ownedLists (Namespace ns) root codes
  | null candidates || M.null builders || M.null starters || M.null loops || made==0=Nothing
  | otherwise=Just (root {functionBody=rootBody},M.fromList [(codeId c,c) | c<-changed++wanted],made)
  where
    entries=Entry (DefinitionCallee (functionName root)) [] (functionParameters root) (functionBody root)
      :[Entry (CodeCallee k) (codeCaptures c) (codeParameters c) (codeBody c) | (k,c)<-M.toList codes,codeKind c==EntryCode]
    candidates=[(k,e) | e@(Entry (CodeCallee k@(CodeId n)) _ _ _)<-entries,"$worker.trmc." `isPrefixOf` n]
    builders=M.fromList [(k,b) | (k,e)<-candidates,Just b<-[builderTwin ns e]]
    starters=M.fromList [(k,s) | e@(Entry (CodeCallee k) _ _ _)<-entries,M.notMember k builders,Just s<-[starterTwin ns builders e]]
    loops=M.fromList [(entryCallee e,(length (entryParameters e),twin)) | e<-entries,Just twin<-[loopTwin ns starters e]]
    -- a call of a loop with a list a starter has just built
    site e=case callOf e of
      Just (callee,caps,args) | Just (arity,(i,key,_))<-M.lookup callee loops,length args==arity,
        isJust (starterCall starters (args!!i))->(e {exprNode=CodeCall key caps args},1)
      _->(e,0::Int)
    sites body=let marked=[n | x<-nodes body,let (_,n)=site x] in (if sum marked==0 then body else everywhere (fst . site) body,sum marked)
    (rootBody,rootMade)=sites (functionBody root)
    coded=[(c,sites (codeBody c)) | c<-M.elems codes]
    changed=[c {codeBody=b} | (c,(b,n))<-coded,n>0]
    made=rootMade+sum [n | (_,(_,n))<-coded]
    -- the twins the sites reach
    twins=M.fromList ([(k,c) | (_,(_,k,c))<-M.elems loops]++[(starterKey s,starterCode s) | s<-M.elems starters]
      ++[(builderKey b,builderCode b) | b<-M.elems builders])
    references body=[k | x<-nodes body,CodeCall k _ _<-[exprNode x],M.member k twins]
    reach seen pending
      | S.null pending=seen
      | otherwise=let next=seen `S.union` pending
                  in reach next (S.fromList (concat [references (codeBody (twins M.! k)) | k<-S.toList pending]) S.\\ next)
    wanted=[twins M.! k | k<-S.toList (reach S.empty (S.fromList (references rootBody++concatMap (references . codeBody) changed)))]
