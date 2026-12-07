-- Local products on typed Core: a tuple or record that is built only to be
-- taken apart never needs its cell.
--
--     zipV xs ys = case (xs, ys) of (x :: xr, y :: yr) -> ... | _ -> Nil
--     inner = if row then (w + g, h) else (w, h + g); (iw, ih) = inner
--
-- Three rewrites:
--
-- 1. A local (or a case scrutinee) whose value is a tuple, record or
--    constructor (not of a linear type) written in place, read only by
--    field, by a pattern that takes it apart, or as the scrutinee of a case
--    whose patterns take it apart (at its place, if the case has several
--    scrutinees; a constructor's patterns name it): each field gets
--    a local of its own, evaluated where the product was, in field order. A
--    case over it matches the fields (a match of several scrutinees). No
--    work is repeated, so this is done at every width.
-- 2. A local whose value is a tree of lets and tests ending in one tuple
--    or record shape on every path (Core.Typed.Reuse.cheapTree: cheap, pure, at
--    most 64 nodes): each field gets a copy of the tree that keeps that
--    field. The copies repeat the tests instead of allocating. The first
--    copy evaluates what the original did up to its first field, so the
--    first trap is the original's. Lets, pattern bindings and entry ticks
--    in front of the first test run once, outside. Only at the widths
--    `copied` admits: where private products exist, a tree of two to eight
--    fields is left to rewrite 3.
-- 3. Local packs (`localPacksClosed`, the last link stage): a local whose
--    value is such a tree, of any size, at a width the copies leave alone
--    (two to eight fields, where the target answers products in
--    registers), read only by field, keeps the tree as it is, marked
--    (`LocalPack`). Its fields answer in registers: the branches meet in
--    one join with a parameter per field (Codegen.Expression.lowerProduct), the
--    tests run once, as written, and no cell is built. What is in front of
--    the first test runs once, outside, as for the copies. A pack may also
--    end in an update of a record planned over one layout
--    (`{ r | f = x }`), which erasure writes as one product. A value that
--    is only evaluated (the first part of a sequence) is packed the same
--    way: no field is read, and no cell is built. Erasure writes each
--    product of the tree as `$product.packN`, as the erased optimizer's
--    packs did.
--
-- These were the erased optimizer's LocalProducts and LocalPacks passes,
-- deleted in slices 6a and 6f. On checked code, the functions they serve
-- keep the typed lowering.
module Core.Typed.LocalProducts (localProductsClosed,localPacksClosed) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Walk
import Core.Typed.FieldWorkers (closedRow)
import Core.Typed.Reuse (cheapTree,cheapBranches)
import Core.Identity
import Type.Syntax (Type(..),Scheme(..))
import Ownership.TypeShape (linShapeT)
import Control.Monad.State.Strict
import Data.Functor.Const (Const(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Maybe (isJust)
import Data.List (sort)

-- True: something changed.
localProductsClosed :: Namespace -> TypeContext -> (Int -> Bool) -> ClosedFunction -> Either String (ClosedFunction,Bool)
localProductsClosed (Namespace ns) types@(TypeContext linears _) copied input
  | not changed=pure (input,False)
  | otherwise=do
      output<-rewriteClosed types (\_ _->Right (root',codes')) input
      pure (output,True)
  where
    root=closedRoot input
    space=Namespace (ns++"/locals/"++functionName root)
    ((root',codes'),(_,count))=runState (do
      body<-go (functionBody root)
      codes<-traverse (\c->(\b->c {codeBody=b}) <$> go (codeBody c)) (closedCode input)
      pure (root {functionBody=body},codes)) (0::Int,0::Int)
    changed=count>0

    go :: Expr -> State (Int,Int) Expr
    go e0=do
      e<-mapChildrenM go e0
      case exprNode e of
        Let b rhs body | Just shape<-owned rhs,Just uses<-readOnly (binderId b) shape body->ticked rhs <$> split e b shape (inPlace rhs) uses body
        Let b rhs body | Just shape<-tree rhs,copied (width shape),Just uses<-readOnly (binderId b) shape body->copies e b shape rhs uses body
        Let b rhs body | Just c<-headTest rhs->tested c rhs e (\rhs'->case tree rhs' of
          Just shape | copied (width shape),Just uses<-readOnly (binderId b) shape body->Just (copies e b shape rhs' uses body)
          _->Nothing)
        LetPattern p rhs body | Just shape<-owned rhs,Just names<-taken shape p->ticked rhs <$> spread e shape (inPlace rhs) names body
        LetPattern p rhs body | Just shape<-tree rhs,copied (width shape),Just names<-taken shape p->copyInto e shape rhs names body
        LetPattern p rhs body | Just c<-headTest rhs->tested c rhs e (\rhs'->case tree rhs' of
          Just shape | copied (width shape),Just names<-taken shape p->Just (copyInto e shape rhs' names body)
          _->Nothing)
        -- an update of a record written in place: a record of its fields
        -- (each evaluated, in order, before the replacements) and the
        -- replacements. Closing has planned every update.
        PlannedUpdate b plan | (front,x)<-prefix b,Just shape@(Record names)<-owned x,Just fs<-planned names plan->do
          (wrap,refs)<-fields shape (inPlace x)
          bump
          let mine=zip names refs
          pure (front (ticked x (wrap (e {exprNode=RecordValue [(n,case u of ReplaceField v->v;_->own mine n) | (n,u)<-fs]}))))
        Match style [s] alts | Just shape<-owned s,Just alts'<-mapM (expanded shape [True]) alts->do
          (wrap,refs)<-fields shape (inPlace s)
          bump
          pure (ticked s (wrap (e {exprNode=Match (clauses style) refs alts'})))
        MatchTail style [s] alts k | Just shape<-owned s,Just alts'<-mapM (expanded shape [True]) alts->do
          (wrap,refs)<-fields shape (inPlace s)
          bump
          pure (ticked s (wrap (e {exprNode=MatchTail (clauses style) refs alts' k})))
        _->pure e

    -- the first test's condition (or scrutinee) is evaluated once, before
    -- anything else the tree does: in a local of its own, behind the lets
    -- in front, it is a variable, and the tree may be cheap
    tested c rhs e attempt=do
      t<-fresh (exprType c) "$test"
      case attempt (hoist t rhs) of
        Just rewrite->rewrite
        Nothing->pure e
    hoist t x=case exprNode x of
      Note y->hoist t y
      Let b a rest->x {exprNode=Let b a (hoist t rest)}
      LetPattern p a rest->x {exprNode=LetPattern p a (hoist t rest)}
      If c a b->bindTo t c (x {exprNode=If (ref t) a b})
      Match CaseMatch [c] alts->bindTo t c (x {exprNode=Match CaseMatch [ref t] alts})
      MatchTail CaseMatch [c] alts k->bindTo t c (x {exprNode=MatchTail CaseMatch [ref t] alts k})
      _->x
    bindTo t c x=Expr (exprType x) (exprShape x) Generated Nothing (Let t c x)

    -- a product written in place that may be taken apart: not a value of
    -- a linear type, whose construction and match the ownership checks see
    owned x=case written x of
      Just (Con _ _) | TC name<-typeHead (exprType x),name `elem` linears->Nothing
      shape->shape
    typeHead (TAp f _)=typeHead f
    typeHead t=t

    -- the entry ticks in front of a product (an inlined constructor
    -- function's) still run first, in front of its fields
    ticked x out=foldr (\t rest->Expr (exprType rest) (exprShape rest) Generated Nothing (Sequence t rest)) out (fst (ticks x))

    own mine n=maybe (error "local products: no such field") id (lookup n mine)

    bump :: State (Int,Int) ()
    bump=modify (\(n,k)->(n,k+1))
    fresh :: Type -> String -> State (Int,Int) Binder
    fresh ty name=do
      (n,k)<-get
      put (n+1,k)
      pure (Binder (BinderId space n) name (Forall [] [] ty) (linShapeT linears ty))
    ref b=Expr (binderType b) (binderShape b) Generated Nothing (Var (Local (binderId b)))
    clauses (FunctionMatch owner)=FunctionMatch owner
    clauses CaseMatch=FunctionMatch "case"

    -- the fields of a product written in place, each in a local of its own
    -- unless it is a local or a literal already; in field order
    fields shape x=do
      bound<-mapM (\(i,f)->if trivial f then pure (Nothing,f) else do
        b<-fresh (exprType f) ("$field"++show i)
        pure (Just (b,f),ref b)) (zip [0::Int ..] (ordered shape x))
      let wrap inner=foldr (\(b,f) rest->Expr (exprType inner) (exprShape inner) Generated Nothing (Let b f rest)) inner [bf | (Just bf,_)<-bound]
      pure (wrap,map snd bound)

    -- rewrite 1, a local
    split _ b shape x uses body=do
      let es=ordered shape x
      locals<-mapM (\(i,f)->fresh (exprType f) (binderName b++"#"++show i)) (zip [0::Int ..] es)
      bump
      let body'=replace (binderId b) shape locals uses body
      pure (foldr (\(l,f) rest->Expr (exprType rest) (exprShape rest) Generated Nothing (Let l f rest)) body' (zip locals es))
    -- rewrite 1, a pattern binding
    spread _ shape x names body=do
      bump
      pure (bindAll (zip names (ordered shape x)) body)
    -- rewrite 2, a local
    copies _ b shape rhs uses body=do
      let (front,branching)=prefix rhs
      made<-mapM (\i->copy i shape branching) [0..width shape-1]
      locals<-mapM (\(i,c)->fresh (exprType c) (binderName b++"#"++show i)) (zip [0::Int ..] made)
      bump
      let body'=replace (binderId b) shape locals uses body
      pure (front (foldr (\(l,c) rest->Expr (exprType rest) (exprShape rest) Generated Nothing (Let l c rest)) body' (zip locals made)))
    -- rewrite 2, a pattern binding
    copyInto _ shape rhs names body=do
      let (front,branching)=prefix rhs
      made<-mapM (\i->copy i shape branching) [0..width shape-1]
      bump
      pure (front (bindAll (zip names made) body))

    -- each pattern of a field binds that field's value; a wildcard field is
    -- still evaluated (a fresh local), so its trap stays
    bindAll pairs body=foldr one body pairs
      where
        one (q,x) rest=case q of
          Just p | Bind b<-patNode p->Expr (exprType rest) (exprShape rest) Generated Nothing (Let b x rest)
          Just p->Expr (exprType rest) (exprShape rest) Generated Nothing (LetPattern p x rest)
          Nothing->Expr (exprType rest) (exprShape rest) Generated Nothing (Sequence x rest)

    -- the copy of a tree that keeps field i, under binders of its own
    copy i shape t=do
      let originals=allBinders t
      ids<-mapM (\b->do b'<-fresh (binderType b) (binderName b);pure (binderId b,binderId b')) originals
      pure (keep i shape (renameBinders (M.fromList ids) t))
    keep i shape t=case exprNode t of
      Note x->keep i shape x
      Let b a rest->let r=keep i shape rest in retype r t (Let b a r)
      Sequence a rest->let r=keep i shape rest in retype r t (Sequence a r)
      If c a b->let a'=keep i shape a;b'=keep i shape b in retype a' t (If c a' b')
      Match CaseMatch [s] alts->case [Alternative ps gs (keep i shape arm) | Alternative ps gs arm<-alts] of
        alts'@(Alternative _ _ first:_)->retype first t (Match CaseMatch [s] alts')
        []->t
      MatchTail CaseMatch [s] alts k->let k'=keep i shape k in
        retype k' t (MatchTail CaseMatch [s] [Alternative ps gs (keep i shape arm) | Alternative ps gs arm<-alts] k')
      Fail m->let ty=fieldType i shape (exprType t) in Expr ty (linShapeT linears ty) Generated Nothing (Fail m)
      _->ordered shape t!!i
    retype like t node=t {exprType=exprType like,exprShape=exprShape like,exprOrigin=Generated,exprNode=node}
    -- the type of field i of a product of this shape and type
    fieldType i shape ty=case (shape,ty) of
      (Tuple _,TTupT tys) | i<length tys->tys!!i
      (Record names,_) | Just row<-closedRow ty,i<length names,Just t<-lookup (names!!i) row->t
      _->ty

-- Rewrite 3, the last link stage: a local (or a pattern binding, or a value
-- only evaluated) whose value is a cheap tree of one tuple or record shape
-- (or an update planned over one record layout), at a width `packed` admits,
-- read only by field (taken apart by the pattern), keeps the tree, marked
-- as a local pack. True: something changed.
localPacksClosed :: TypeContext -> (Int -> Bool) -> ClosedFunction -> Either String (ClosedFunction,Bool)
localPacksClosed types packed input
  | count==0=pure (input,False)
  | otherwise=do
      output<-rewriteClosed types (\_ _->Right (root',codes')) input
      pure (output,True)
  where
    root=closedRoot input
    ((root',codes'),count)=runState (do
      body<-go (functionBody root)
      codes<-traverse (\c->(\b->c {codeBody=b}) <$> go (codeBody c)) (closedCode input)
      pure (root {functionBody=body},codes)) (0::Int)
    go :: Expr -> State Int Expr
    go e0=do
      e<-mapChildrenM go e0
      case exprNode e of
        Let b rhs body | Just shape<-candidate rhs,isJust (readOnly (binderId b) shape body),readsField (binderId b) shape body->
          mark rhs (\x->e {exprNode=Let b x body})
        LetPattern p rhs body | Just shape<-candidate rhs,Just names<-taken shape p,any isJust names->
          mark rhs (\x->e {exprNode=LetPattern p x body})
        -- a value only evaluated, such as a field a pattern binding leaves
        -- out (rewrite 1): its products need no cell either
        Sequence a rest | Just _<-candidate a->
          mark a (\x->e {exprNode=Sequence x rest})
        _->pure e
    candidate rhs=case treeWith packLeaf cheapBranches rhs of
      Just shape | packable shape,packed (width shape),joinFree (branching rhs)->Just shape
      _->Nothing
    packable shape=case shape of Tuple _->True;Record _->True;Con _ _->False
    -- what is in front of the first test runs once, outside
    mark rhs rebuild=do
      modify (+1)
      let (front,branching')=prefix rhs
          marked=Expr (exprType branching') (exprShape branching') Generated Nothing (LocalPack branching')
      pure (front (rebuild marked))

-- A product shape: a tuple of n fields, or a record with its field names in
-- layout order.
-- A constructor's shape keeps its fields' types: a constructor whose fields
-- are not typed gives each pattern of it type variables of its own, and a
-- pattern is matched against a field directly only where the types agree.
data Shape=Tuple Int | Record [String] | Con String [Type] deriving (Eq,Show)

width :: Shape -> Int
width (Tuple n)=n
width (Record fs)=length fs
width (Con _ tys)=length tys

unNote :: Expr -> Expr
unNote e=case exprNode e of Note x->unNote x;_->e

-- A pack ends in products on every path. Erasure gives an arm of a `case`
-- that needs more than one test, and is not the last, a join for the arms
-- after it (Core.Typed.Erase.caseArmsWith): a lambda, which is not a
-- product. A `case` with such an arm is not packed.
joinFree :: Expr -> Bool
joinFree x=case exprNode x of
  Note y->joinFree y
  Let _ _ b->joinFree b
  Sequence _ b->joinFree b
  If _ a b->joinFree a && joinFree b
  Match CaseMatch [_] alts->
    and [tests p+length gs<=1 | Alternative [p] gs _<-drop 1 (reverse alts)] && all (\(Alternative _ _ arm)->joinFree arm) alts
  MatchTail CaseMatch [_] alts k->joinFree k && all (\(Alternative _ _ arm)->joinFree arm) alts
  _->True
  where
    tests p=case patNode p of
      IntegerPattern _->1::Int
      StringPattern _->1
      ConstructorPattern _ ps->1+sum (map tests ps)
      TuplePattern ps->1+sum (map tests ps)
      _->0

-- Some field of the local is read. A local only tested for its shape is
-- not packed: the let normalization after the link stages
-- (Core.Opt.Normalize.normIn, and the typed plan's copy of it) moves the
-- value of a let read only by a tag test into the test, and a pack is
-- lowered only where it is bound.
readsField :: BinderId -> Shape -> Expr -> Bool
readsField x0 shape body=any here (everything body)
  where
    xs=aliases x0 body
    everything n=n:concatMap everything (getConst (mapChildrenM (\c->Const [c]) n))
    here n=case exprNode n of
      RecordField b (_:_)->isX b
      PlannedUpdate b (UpdatePlan _ branches)->isX b && or [kept u | UpdateBranch _ fs<-branches,(_,u)<-fs]
      LetPattern p b _->isX b && splits p
      Match _ ss alts->or [isX s && any (place i) alts | (i,s)<-zip [0..] ss]
      MatchTail _ ss alts _->or [isX s && any (place i) alts | (i,s)<-zip [0..] ss]
      _->False
    kept u=case u of ReplaceField _->False;_->True
    place i (Alternative ps _ _)=case drop i ps of
      p:_->splits p
      []->False
    splits p=maybe False (any isJust) (taken shape p)
    isX b=case exprNode (unNote b) of
      Var (Local u)->u `S.member` xs
      _->False

trivial :: Expr -> Bool
trivial e=case exprNode (unNote e) of
  Var (Local _)->True
  IntValue _->True
  BoolValue _->True
  StringValue _->True
  _->False

-- The condition or scrutinee of the first test of a tree, behind its lets,
-- when it is not a variable already.
headTest :: Expr -> Maybe Expr
headTest e=case exprNode e of
  Note x->headTest x
  Let _ _ rest->headTest rest
  LetPattern _ _ rest->headTest rest
  If c _ _ | not (variable c)->Just c
  Match CaseMatch [c] _ | not (variable c)->Just c
  MatchTail CaseMatch [c] _ _ | not (variable c)->Just c
  _->Nothing
  where variable x=case exprNode (unNote x) of Var (Local _)->True;_->False

-- The entry ticks in front of an expression, and what follows them.
ticks :: Expr -> ([Expr],Expr)
ticks e=case exprNode e of
  Note x->ticks x
  Sequence t rest | EntryTick<-exprNode (unNote t)->let (ts,x)=ticks rest in (t:ts,x)
  _->([],e)

inPlace :: Expr -> Expr
inPlace=snd . ticks

-- A product written in place, behind any entry ticks.
written :: Expr -> Maybe Shape
written e=case exprNode x of
  TupleValue xs@(_:_)->Just (Tuple (length xs))
  Construct k xs@(_:_)->Just (Con k (map exprType xs))
  RecordValue fs@(_:_) | Just row<-closedRow (exprType x),length row==length fs->Just (Record (map fst row))
  _->Nothing
  where x=inPlace e

-- A cheap tree ending in one product shape written in place. The lets and
-- entry ticks in front of its first test run once, outside the copies, so only what comes
-- after them must be cheap.
tree :: Expr -> Maybe Shape
tree=treeWith copyable cheapTree

-- The products a copy keeps one field of: a tuple or record written in
-- place.
copyable :: Expr -> Maybe Shape
copyable x=case written x of
  Just (Con _ _)->Nothing
  shape->shape

-- The products a pack ends in: those, and an update of a record planned
-- over one layout, which erasure writes in place, a product of every field
-- of that layout (Core.Typed.Erase.plannedUpdate). Field reads of such a
-- record have that layout only, so the pack answers them all.
packLeaf :: Expr -> Maybe Shape
packLeaf x=case exprNode (unNote x) of
  PlannedUpdate _ (UpdatePlan _ [UpdateBranch _ fs@(_:_)])->Just (Record (map fst fs))
  _->copyable x

-- `leaf`: the products the tree may end in; `cheapEnough`: the test of
-- what comes after the lets in front (a tree that is copied is bounded in
-- size, a pack is not)
treeWith :: (Expr -> Maybe Shape) -> (Expr -> Bool) -> Expr -> Maybe Shape
treeWith leaf cheapEnough e
  | not (cheapEnough (branching e))=Nothing
  | otherwise=case shapes e of
      Just [s]->Just s
      _->Nothing
  where
    shapes x=case exprNode x of
      Note y->shapes y
      Let _ _ b->shapes b
      Sequence t b | EntryTick<-exprNode (unNote t)->shapes b
      LetPattern _ _ b->shapes b
      If _ a b->merge <$> shapes a <*> shapes b
      Match CaseMatch [_] alts->foldr merge [] <$> traverse (\(Alternative _ _ arm)->shapes arm) alts
      MatchTail CaseMatch [_] alts k->foldr merge [] <$> traverse shapes (k:[arm | Alternative _ _ arm<-alts])
      Fail _->Just []
      _->(:[]) <$> leaf x
    merge a b=foldr (\s acc->if s `elem` acc then acc else s:acc) b a

-- The lets, pattern bindings and entry ticks in front of the first test of
-- a tree, which run once, outside the copies or the pack, and what follows
-- them.
prefix :: Expr -> (Expr -> Expr,Expr)
prefix t=case exprNode t of
  Note x->prefix x
  Let b a rest->let (f,r)=prefix rest in (\inner->Expr (exprType inner) (exprShape inner) Generated Nothing (Let b a (f inner)),r)
  LetPattern p a rest->let (f,r)=prefix rest in (\inner->Expr (exprType inner) (exprShape inner) Generated Nothing (LetPattern p a (f inner)),r)
  Sequence a rest | EntryTick<-exprNode (unNote a)->
    let (f,r)=prefix rest in (\inner->Expr (exprType inner) (exprShape inner) Generated Nothing (Sequence a (f inner)),r)
  _->(id,t)

-- A tree without the lets, pattern bindings and entry ticks in front of its
-- first test.
branching :: Expr -> Expr
branching e=case exprNode e of
  Note x->branching x
  Let _ _ rest->branching rest
  LetPattern _ _ rest->branching rest
  Sequence t rest | EntryTick<-exprNode (unNote t)->branching rest
  _->e

-- The fields of a product written in place, in shape order.
ordered :: Shape -> Expr -> [Expr]
ordered shape e=case (shape,exprNode (unNote e)) of
  (Tuple _,TupleValue xs)->xs
  (Record names,RecordValue fs)->[x | n<-names,Just x<-[lookup n fs]]
  (Con _ _,Construct _ xs)->xs
  _->[]

-- How the body reads the local. Nothing: it is used whole somewhere.
data Use=Use

readOnly :: BinderId -> Shape -> Expr -> Maybe Use
readOnly x0 shape body
  | ok body=Just Use
  | otherwise=Nothing
  where
    xs=aliases x0 body
    ok e=case exprNode e of
      Var (Local u)->u `S.notMember` xs
      Let _ a rest | isX a->ok rest
      RecordField b (f:_) | isX b,Record names<-shape->f `elem` names
      PlannedUpdate b plan | isX b,Record names<-shape,Just fields<-planned names plan->all ok [x | (_,ReplaceField x)<-fields]
      LetPattern p b rest | isX b->isJust (taken shape p) && ok rest
      Match _ ss alts | any isX ss->scrutinized ss alts
      MatchTail _ ss alts k | any isX ss->scrutinized ss alts && ok k
      ClosureValue _ captures->not (any (`S.member` xs) captures)
      CodeCall _ captures args->not (any (`S.member` xs) captures) && all ok args
      JoinCall _ captures args->not (any (`S.member` xs) captures) && all ok args
      ReuseCell root y->root `S.notMember` xs && ok y
      ListBuilder root cursor y->root `S.notMember` xs && cursor `S.notMember` xs && ok y
      _->and (getConst (mapChildrenM (\c->Const [ok c]) e))
    -- every pattern at the local's places takes it apart
    scrutinized ss alts=
      all (isJust . expanded shape (map isX ss)) alts && all ok [s | s<-ss,not (isX s)] && all altOk alts
    altOk (Alternative _ gs b)=all guardOk gs && ok b
    guardOk (BoolGuard g)=ok g
    guardOk (PatternGuard _ g)=ok g
    isX b=case exprNode (unNote b) of
      Var (Local u)->u `S.member` xs
      _->False

-- The local and the locals bound to it (a case's scrutinee is bound to a
-- local of its own when it is closed). Typed binders are unique, so the
-- walk over the whole body speaks for each one's scope.
aliases :: BinderId -> Expr -> S.Set BinderId
aliases x body=grow (S.singleton x)
  where
    pairs=[(y,u) | n<-everything body,Let y a _<-[exprNode n],Var (Local u)<-[exprNode (unNote a)]]
    grow known=let more=S.fromList [binderId y | (y,u)<-pairs,u `S.member` known] `S.union` known
               in if S.size more==S.size known then known else grow more
    everything n=n:concatMap everything (getConst (mapChildrenM (\c->Const [c]) n))

-- A pattern that takes the product apart: per field, the pattern that binds
-- it (Nothing: the field is not bound).
taken :: Shape -> Pattern -> Maybe [Maybe Pattern]
taken shape p=case (shape,patNode p) of
  (Tuple n,TuplePattern qs) | length qs==n->Just (map field qs)
  (Con k tys,ConstructorPattern k' qs) | k==k',agrees tys qs->Just (map field qs)
  (Record names,RecordPattern fs) | all ((`elem` names) . fst) fs->
    Just [fmap (\b->Pattern (binderType b) (binderName b) (Bind b)) (lookup n fs) | n<-names]
  _->Nothing
  where
    field q=case patNode q of
      Wildcard->Nothing
      _->Just q


-- An alternative of a match of several scrutinees, with the pattern at each
-- marked place (a product of this shape) replaced by its field patterns. A
-- constructor's place must name that constructor.
expanded :: Shape -> [Bool] -> Alternative -> Maybe Alternative
expanded shape marks (Alternative ps gs body)
  | length ps/=length marks=Nothing
  | otherwise=(\qss->Alternative (concat qss) gs body) <$> sequence (zipWith place marks ps)
  where
    place False p=Just [p]
    place True p=case (shape,patNode p,patType p) of
      (Tuple n,TuplePattern qs,_) | length qs==n->Just qs
      (Tuple n,Wildcard,TTupT tys) | length tys==n->Just [Pattern t "_" Wildcard | t<-tys]
      (Con k tys,ConstructorPattern k' qs,_) | k==k',agrees tys qs->Just qs
      _->Nothing

-- The body with the local's reads going to the field locals.
replace :: BinderId -> Shape -> [Binder] -> Use -> Expr -> Expr
replace x0 shape locals _ body=go body
  where
    xs=aliases x0 body
    ref b=Expr (binderType b) (binderShape b) Generated Nothing (Var (Local (binderId b)))
    index f=case shape of
      Record names->lookup f (zip names [0..])
      _->Nothing
    field n=maybe (error "local products: no such field") (ref . (locals!!)) (index n)
    rebuilt e fs=e {exprNode=RecordValue fs}
    go e=case exprNode e of
      Let _ a rest | isX a->go rest
      -- an update of the record: a record of its fields and the
      -- replacements (both erase in field-name order)
      PlannedUpdate b plan | isX b,Record names<-shape,Just fields<-planned names plan->
        rebuilt e [(n,case u of ReplaceField v->go v;_->field n) | (n,u)<-fields]
      RecordField b (f:rest) | isX b,Just i<-index f->
        let v=ref (locals!!i)
        in if null rest then v {exprType=exprType e,exprShape=exprShape e} else e {exprNode=RecordField v rest}
      LetPattern p b rest | isX b,Just qs<-taken shape p->
        foldr (\(q,l) inner->case q of
          Nothing->inner
          Just pat | Bind bb<-patNode pat->Expr (exprType inner) (exprShape inner) Generated Nothing (Let bb (ref l) inner)
          Just pat->Expr (exprType inner) (exprShape inner) Generated Nothing (LetPattern pat (ref l) inner)) (go rest) (zip qs locals)
      Match style ss alts | any isX ss,Just alts'<-mapM (expanded shape (map isX ss)) alts->
        e {exprNode=Match (clauses style) (scrutinees ss) [Alternative ps (map guard gs) (go b) | Alternative ps gs b<-alts']}
      MatchTail style ss alts k | any isX ss,Just alts'<-mapM (expanded shape (map isX ss)) alts->
        e {exprNode=MatchTail (clauses style) (scrutinees ss) [Alternative ps (map guard gs) (go b) | Alternative ps gs b<-alts'] (go k)}
      _->runState' e
    scrutinees ss=concat [if isX s then map ref locals else [go s] | s<-ss]
    runState' e=evalState (mapChildrenM (pure . go) e) ()
    guard (BoolGuard g)=BoolGuard (go g)
    guard (PatternGuard p g)=PatternGuard p (go g)
    clauses (FunctionMatch owner)=FunctionMatch owner
    clauses CaseMatch=FunctionMatch "case"
    isX b=case exprNode (unNote b) of
      Var (Local u)->u `S.member` xs
      _->False

-- Field patterns of the fields' own types.
agrees :: [Type] -> [Pattern] -> Bool
agrees tys qs=length tys==length qs && and (zipWith (\t q->patType q==t) tys qs)

-- The fields of the one branch of an update plan over this record, when
-- none is a nested update.
planned :: [String] -> UpdatePlan -> Maybe [(String,UpdateField)]
planned names (UpdatePlan _ branches)=case [fs | UpdateBranch _ fs<-branches,sort (map fst fs)==sort names] of
  [fs] | and [simple u | (_,u)<-fs]->Just fs
  _->Nothing
  where simple u=case u of NestedUpdate _->False;_->True
