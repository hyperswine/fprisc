{-# LANGUAGE FlexibleContexts #-}
-- Case of a known constructor, through case-of-case and let-bound constructors.
-- A `case` whose scrutinee is (or ends in, through lets, sequences, ifs,
-- nested cases, or let-bound constructors/tuples with trivial fields) a
-- constructor or tuple value selects its alternative statically and binds the
-- fields in place, so the value is never built. Evaluation and trap order are
-- kept: the fields are evaluated by the same lets, in the same order, before
-- the chosen alternative. Alternatives are moved, never copied, so a rewrite
-- declines whenever two leaves would select the same one. Anything not
-- provably known (an unknown leaf, a guard, a nested pattern) leaves the case
-- untouched.
--
-- After TRMC (`caseKnownAfterTrmcClosed`), two more things are known. A list
-- literal is a constructor: `[x, y]` is `Cons x [y]`, and `[]` is `Nil`.
-- And a local bound to a constructor or a list literal whose fields are not
-- all locals or literals, read only as the scrutinee of cases (through the
-- locals bound to it), first gets a local per such field, evaluated where
-- the value was, in field order; its cases then select their alternatives,
-- and the value is not built. TRMC writes an append as a case over the
-- local that holds the first list (Core.Typed.Trmc.appendBuild): where that
-- list is a literal, its first cell is never built.
module Core.Typed.CaseKnown (caseKnownClosed,caseKnownAfterTrmcClosed) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Verify (sameType)
import Core.Typed.Walk
import Core.Identity
import Type.Syntax (Type(..),Scheme(..))
import Ownership.TypeShape (linShapeT)
import Control.Monad (guard)
import Control.Monad.State.Strict
import Control.Monad.Writer.Strict
import Data.Functor.Const (Const(..))
import Data.Monoid (Any(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- The Bool reports whether any case was resolved.
caseKnownClosed :: TypeContext -> ClosedFunction -> Either String (ClosedFunction,Bool)
caseKnownClosed types=mapClosedChanged types (Right . rewrite False types)
  (\code->let (f,changed)=rewrite False types (codeAsFunction code) in Right (code {codeBody=functionBody f},changed))

-- After TRMC: list literals are constructors, and a local read only as the
-- scrutinee of cases gets its fields named first. Nothing changes when no
-- case is resolved.
caseKnownAfterTrmcClosed :: Namespace -> TypeContext -> ClosedFunction -> Either String (ClosedFunction,Bool)
caseKnownAfterTrmcClosed (Namespace ns) types@(TypeContext linears _) input=do
  named<-if count==0 then pure input else rewriteClosed types (\_ _->Right (root',codes')) input
  (output,changed)<-mapClosedChanged types (Right . rewrite True types)
    (\code->let (f,c)=rewrite True types (codeAsFunction code) in Right (code {codeBody=functionBody f},c)) named
  pure (if changed then (output,True) else (input,False))
  where
    root=closedRoot input
    space=Namespace (ns++"/known/"++functionName root)
    ((root',codes'),count)=runState (do
      body<-name (functionBody root)
      codes<-traverse (\c->(\b->c {codeBody=b}) <$> name (codeBody c)) (closedCode input)
      pure (root {functionBody=body},codes)) (0::Int)
    name :: Expr -> State Int Expr
    name e0=do
      e<-mapChildrenM name e0
      case exprNode e of
        Let b rhs body | (wrap,core)<-stripEntryTicks rhs,Just fs<-cellFields core,not (all simple fs),
          onlyScrutinized (binderId b) body->do
            bound<-mapM (\(i,f)->if simple f then pure (Nothing,f) else do
              v<-fresh (exprType f) (binderName b++"#"++show i)
              pure (Just (v,f),ref v)) (zip [0::Int ..] fs)
            let lets inner=foldr (\(v,f) rest->generated rest (Let v f rest)) inner [vf | (Just vf,_)<-bound]
                core'=core {exprOrigin=Generated,exprNode=Construct (cellName core) (map snd bound)}
            pure (wrap (lets (e {exprNode=Let b core' body})))
        _->pure e
    fresh ty n=do
      k<-get
      put (k+1)
      pure (Binder (BinderId space k) n (Forall [] [] ty) (linShapeT linears ty))
    ref v=Expr (binderType v) (binderShape v) Generated Nothing (Var (Local (binderId v)))
    simple f=case exprNode (unNote f) of
      Var _->True;IntValue _->True;StringValue _->True;BoolValue _->True;ListValue []->True
      _->False

-- A cell written in place: a constructor with fields, or a list literal (the
-- constructor Cons of its first element and the literal of the rest).
cellFields :: Expr -> Maybe [Expr]
cellFields x=case exprNode x of
  Construct _ fs@(_:_)->Just fs
  ListValue (h:t)->Just [h,x {exprOrigin=Generated,exprNode=ListValue t}]
  _->Nothing

cellName :: Expr -> String
cellName x=case exprNode x of
  Construct k _->k
  _->"Cons"

-- The local, through the locals bound to it, is read only as the one
-- scrutinee of cases, at least once.
onlyScrutinized :: BinderId -> Expr -> Bool
onlyScrutinized x body=any scrutinee (everything body) && ok body
  where
    xs=aliases x body
    isX a=case exprNode (unNote a) of
      Var (Local u)->u `S.member` xs
      _->False
    none=not . any (`S.member` xs)
    scrutinee n=case exprNode n of
      Match CaseMatch [s] _->isX s
      MatchTail CaseMatch [s] _ _->isX s
      _->False
    ok n=case exprNode n of
      Var (Local u)->u `S.notMember` xs
      Let _ a rest | isX a->ok rest
      Match CaseMatch [s] alts | isX s->all alt alts
      MatchTail CaseMatch [s] alts k | isX s->all alt alts && ok k
      ClosureValue _ cs->none cs
      CodeCall _ cs args->none cs && all ok args
      JoinCall _ cs args->none cs && all ok args
      ReuseCell r y->r `S.notMember` xs && ok y
      ListBuilder r c y->none [r,c] && ok y
      _->all ok (children n)
    alt (Alternative _ gs b)=all guardOk gs && ok b
    guardOk (BoolGuard g)=ok g
    guardOk (PatternGuard _ g)=ok g

-- The local and the locals bound to it. Typed binders are unique, so the
-- walk over the whole body speaks for each one's scope.
aliases :: BinderId -> Expr -> S.Set BinderId
aliases x body=grow (S.singleton x)
  where
    pairs=[(y,u) | n<-everything body,Let y a _<-[exprNode n],Var (Local u)<-[exprNode (unNote a)]]
    grow known=let more=S.fromList [binderId y | (y,u)<-pairs,u `S.member` known] `S.union` known
               in if S.size more==S.size known then known else grow more

everything :: Expr -> [Expr]
everything n=n:concatMap everything (children n)

children :: Expr -> [Expr]
children e=getConst (mapChildrenM (\c->Const [c]) e)


generated :: Expr -> Node -> Expr
generated rest n=rest {exprOrigin=Generated,exprNode=n}

-- Strip leading EntryTick wrappers (inserted by Core.Typed.Inline) while
-- returning a wrapper that preserves the tick in place.
stripEntryTicks :: Expr -> (Expr -> Expr,Expr)
stripEntryTicks e=case exprNode (unNote e) of
  Sequence a rest | isEntryTick a ->
    let (w,core)=stripEntryTicks rest
     in (\x->generated x (Sequence a (w x)),core)
  Let tb a rest | isEntryTick a, binderId tb `notElem` localUses rest ->
    let (w,core)=stripEntryTicks rest
     in (\x->generated x (Sequence a (w x)),core)
  _->(id,e)

isEntryTick :: Expr -> Bool
isEntryTick e=case exprNode (unNote e) of EntryTick->True; _->False

data Known=Con String [Expr] | Tup [Expr] | Rec (M.Map String Expr)
-- Yes carries the binding wrappers, outermost (first field) first.
data Result=NoMatch | Unsure | Yes [Expr -> Expr]

-- `lists`: list literals are constructors (after TRMC).
rewrite :: Bool -> TypeContext -> Function -> (Function,Bool)
rewrite lists (TypeContext _ constructors) input=go (4::Int) False (functionBody input)
  where
    go 0 anyChanged b=(input {functionBody=b},anyChanged)
    go rounds anyChanged b=
      let (b',Any changed)=runWriter (walk M.empty b)
       in if changed then go (rounds-1) True b' else (input {functionBody=b'},anyChanged)

    walk env e=case exprNode e of
      Let b rhs body -> do
        rhs'<-walk env rhs
        let (rhsWrap,rhsCore)=stripEntryTicks rhs'
            env1=case known env (unNote rhsCore) of
              Just k | all trivial (fields k) || projectionValue rhsCore->M.insert (binderId b) k env
              _->env
        body'<-walk env1 body
        let e'=e {exprNode=Let b rhs' body'}
        case peelCaseTarget (binderId b) body' of
          Just (bodyWrap,alts,fb) | Just r<-evalStateT (leaf env e' alts rhs') S.empty ->
            tell (Any True) >> pure (bodyWrap r)
          -- Inlining can leave a prefix of strict lets inside the
          -- constructor argument. Expose their locals without copying
          -- evaluations or moving them past another argument.
          _ | Just (prefix,cell)<-exposeCell rhs', binderId b `elem` localUses body' ->
                tell (Any True) >> pure (prefix (generated body' (Let b cell body')))
          _->case M.lookup (binderId b) env1 of
            Just _ | binderId b `notElem` localUses body' ->
              tell (Any True) >> pure (rhsWrap body')
            _->pure e'
      MatchTail (FunctionMatch _) args [Alternative ps [] body] _
        | length ps == length args, Just wrap <- irrefutableBinds env ps args -> do
            tell (Any True)
            walk env (wrap body)
      Match (FunctionMatch _) args [Alternative ps [] body]
        | length ps == length args, Just wrap <- irrefutableBinds env ps args -> do
            tell (Any True)
            walk env (wrap body)
      MatchTail CaseMatch [x] alts fb -> do
        alts'<-mapM (walkAlt env) alts
        fb'<-walk env fb
        let e'=e {exprNode=MatchTail CaseMatch [x] alts' fb'}
        case exprNode (unNote x) of
          Var (Local sid) | Just k<-M.lookup sid env,
            Just r<-evalStateT (select e' alts' x k) S.empty ->
              tell (Any True) >> pure r
          _->pure e'
      Match CaseMatch [x] alts -> do
        alts'<-mapM (walkAlt env) alts
        let e'=e {exprNode=Match CaseMatch [x] alts'}
        case exprNode (unNote x) of
          Var (Local sid) | Just k<-M.lookup sid env,
            Just r<-evalStateT (select e' alts' x k) S.empty ->
              tell (Any True) >> pure r
          _->pure e'
      RecordField base (field:rest) -> do
        base'<-walk env base
        case known env (unNote base') of
          -- Inline record literals can reach this fold (not only env
          -- entries, which already require every field trivial). Dropping
          -- a non-trivial sibling would skip its traps/effects.
          Just (Rec fm) | Just val<-M.lookup field fm, not (null rest) || sameType (exprType e) (exprType val),
            all trivial [v | (f,v) <- M.toList fm, f /= field] ->
            tell (Any True) >> (if null rest then pure val else walk env e {exprNode=RecordField val rest})
          _->pure e {exprNode=RecordField base' (field:rest)}
      _->mapChildrenM (walk env) e

    callbackField x=case exprType x of TFn {}->True; _->False
    exposeCell rhs=do
      let (ticks,core)=stripEntryTicks rhs
      Let v value rest<-pure (exprNode core)
      let wrap x=ticks (generated x (Let v value x))
          (more,end)=stripEntryTicks rest
      case exprNode end of
        Construct _ xs | any callbackField xs, all trivial xs -> Just (wrap . more,end)
        Let {} -> do
          (inner,cell)<-exposeCell rest
          pure (wrap . inner,cell)
        _->Nothing

    irrefutableBinds env ps args=foldr step (Just id) (zip ps args)
      where
        step (p,a) acc=case (patNode p,acc) of
          (Bind b,Just w) | sameType (binderType b) (exprType a)->Just (\r->generated r (Let b a (w r)))
          (Wildcard,Just w)->Just (\r->if trivial a then w r else generated r (Sequence a (w r)))
          (ConstructorPattern {},Just w)
            | Var (Local sid)<-exprNode (unNote a), Just k<-M.lookup sid env,
              Yes binds<-matchPat a k p -> Just (\r->foldr ($) (w r) binds)
          _->Nothing

    walkAlt env (Alternative ps gs body)=do
      gs'<-mapM (walkGuard env) gs
      body'<-walk env body
      pure (Alternative ps gs' body')
    walkGuard env (BoolGuard g)=BoolGuard <$> walk env g
    walkGuard env (PatternGuard p g)=PatternGuard p <$> walk env g

    -- Match `body` when it is either `MatchTail CaseMatch [Var sid] alts fb`
    -- (with `sid` unused in `alts`/`fb`) or a chain of single-use aliases and
    -- inlined EntryTicks leading to that MatchTail.
    peelCaseTarget sid body=case exprNode (unNote body) of
      MatchTail CaseMatch [x] alts fb
        | Var (Local xid)<-exprNode (unNote x), xid==sid, not (usedInArms sid alts fb) ->
            Just (id,alts,fb)
      Match CaseMatch [x] alts
        | Var (Local xid)<-exprNode (unNote x), xid==sid, not (any (usedInAlt sid) alts) ->
            Just (id,alts,body)
      Sequence a rest | isEntryTick a -> do
        (w,alts,fb)<-peelCaseTarget sid rest
        pure (\x->generated x (Sequence a (w x)),alts,fb)
      Let tb a rest | isEntryTick a, binderId tb `notElem` localUses rest -> do
        (w,alts,fb)<-peelCaseTarget sid rest
        pure (\x->generated x (Sequence a (w x)),alts,fb)
      Let b rhs rest
        | Var (Local xid)<-exprNode (unNote rhs), xid==sid, sid `notElem` localUses rest ->
            peelCaseTarget (binderId b) rest
      _->Nothing

    usedInArms sid alts fb=sid `elem` localUses fb || any (usedInAlt sid) alts
    usedInAlt sid (Alternative _ gs b)=sid `elem` localUses b || any (elem sid . guardUses) gs
      where
        guardUses (BoolGuard g)=localUses g
        guardUses (PatternGuard _ g)=localUses g
    arity name=case M.lookup name constructors of
      Just (Forall _ _ t)->Just (count t)
      Nothing->Nothing
    count (TFn _ t)=1+count t
    count _=0::Int
    isIntLit e=case exprNode (unNote e) of IntValue _->True; _->False
    trivial e=case exprNode (unNote e) of
      Var {}->True;IntValue _->True;StringValue _->True;BoolValue _->True;ClosureValue {}->True
      ListValue [] | lists->True
      Apply {} | (h,args)<-applicationSpine e, Var (Global n _)<-exprNode h,
        n `elem` ["f64frombits","f32frombits"], all isIntLit args -> True
      _->False
    -- Only propagate nested record trees as projection sources. A sibling
    -- with effects still prevents discarding the original construction.
    projectionValue x=case exprNode (unNote x) of
      RecordValue fs->all (projectionValue . snd) fs
      Var (Global _ _)->False
      ClosureValue _ captures->null captures
      _->trivial x
    known env e=case exprNode e of
      Var (Local sid)->M.lookup sid env
      Construct n xs->Just (Con n xs)
      TupleValue xs->Just (Tup xs)
      RecordValue fs->Just (Rec (M.fromList fs))
      Var (Global n _) | arity n==Just 0->Just (Con n [])
      ListValue [] | lists->Just (Con "Nil" [])
      ListValue (x:xs) | lists->Just (Con "Cons" [x,e {exprOrigin=Generated,exprNode=ListValue xs}])
      Apply {} | (h,args)<-applicationSpine e,Var (Global n _)<-exprNode h,Just k<-arity n,k>0,k==length args->Just (Con n args)
      _->Nothing
    -- One scrutinee leaf, in the context that `outer` (the whole case) replaces.
    leaf env outer alts s=let e=unNote s in case exprNode e of
      Let b rhs rest->
        let (_,rhsCore)=stripEntryTicks rhs
            env'=case known env (unNote rhsCore) of
              Just k | all trivial (fields k)->M.insert (binderId b) k env
              _->env
         in node e . Let b rhs <$> leaf env' outer alts rest
      Sequence a rest->node e . Sequence a <$> leaf env outer alts rest
      If c t f->node e <$> (If c <$> leaf env outer alts t <*> leaf env outer alts f)
      MatchTail style xs inner fb->do
        inner'<-mapM (\(Alternative ps gs b)->Alternative ps gs <$> leaf env outer alts b) inner
        fb'<-leaf env outer alts fb
        pure (node e (MatchTail style xs inner' fb'))
      Fail m->pure (node e (Fail m))
      _->lift (known env e) >>= select outer alts e
      where
        node old n=old {exprType=exprType outer,exprShape=exprShape outer,exprOrigin=Generated,exprNode=n}
    select _ alts e k=goAlt (0::Int) alts
      where
        goAlt _ []=lift Nothing
        goAlt i (Alternative [p] gs body:rest)=case matchPat e k p of
          NoMatch->goAlt (i+1) rest
          Yes binds | null gs->do
            used<-get
            guard (i `S.notMember` used)
            put (S.insert i used)
            pure (foldr ($) body binds)
          _->lift Nothing
        goAlt _ _=lift Nothing
    matchPat leafExpr k p=case (patNode p,k) of
      (Wildcard,_)->Yes [skip a | a<-fields k,not (trivial a)]
      (Bind b,_)->Yes [\rest->generated rest (Let b leafExpr rest)]
      (ConstructorPattern c ps,Con n args)
        | c/=n->NoMatch
        | otherwise->subs ps args
      (TuplePattern ps,Tup args)->subs ps args
      _->Unsure
    fields (Con _ xs)=xs
    fields (Tup xs)=xs
    fields (Rec fm)=M.elems fm
    skip a rest=generated rest (Sequence a rest)
    subs ps args
      | length ps/=length args=Unsure
      | otherwise=foldr combine (Yes []) (zip ps args)
    combine (p,a) acc=case (patNode p,acc) of
      (Wildcard,Yes bs)->Yes ([skip a | not (trivial a)]++bs)
      (Bind b,Yes bs) | sameType (binderType b) (exprType a)->Yes ((\rest->generated rest (Let b a rest)):bs)
      _->Unsure
