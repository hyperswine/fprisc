-- Resolve known, saturated lexical closure calls while types and code IDs
-- still exist. This does not copy a lambda or specialize its code by use type.
module Core.Typed.Resolve (resolveCalls,resolveKnownClosed) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Walk (mapChildrenM)
import Type.Syntax (Type(..),Row(..),Scheme(..))
import Ownership.Shape (isLin,LShape)
import Core.Identity (BinderId(..),Namespace(..))
import Data.Monoid (Any(..),Sum(..))
import qualified Data.Map.Strict as M
import Control.Monad.Identity
import Control.Monad.Writer.Strict
import Data.Functor.Const (Const(..))

resolveCalls :: TypeContext -> ClosedFunction -> Either String ClosedFunction
resolveCalls types input=fst <$> mapClosedChanged types root code input
  where
    contracts=closedContracts input
    rewrite body=let (b,Any c)=runWriter (go M.empty body) in (b,c)
    root f=let (b,c)=rewrite (functionBody f) in Right (if c then f {functionBody=b} else f,c)
    code f=let (b,c)=rewrite (codeBody f) in Right (if c then f {codeBody=b} else f,c)
    known env e=case exprNode e of
      ClosureValue label captures->Just (label,captures)
      Var (Local uid)->M.lookup uid env
      Note x->known env x
      _->Nothing
    -- Only value aliases enter the environment. A stored partial application
    -- may already have evaluated effects and generalized argument types; it
    -- requires a separate checked staging transformation, never substitution.
    go :: M.Map BinderId (CodeId,[BinderId]) -> Expr -> Writer Any Expr
    go env e=case exprNode e of
      Let b rhs body->do
        rhs'<-go env rhs
        let scope=case known env rhs' of
              Just value->M.insert (binderId b) value env
              Nothing->env
        body'<-go scope body
        pure e {exprNode=Let b rhs' body'}
      Apply {}->
        let (head',args)=applicationSpine e
            (fn,Any c1)=runWriter (go env head')
        in case known env fn of
                  Just (label,captures)
                    | Just contract<-M.lookup label contracts,
                      length captures==length (contractCaptures contract),
                      and (zipWith (safeCapture env) captures (contractCaptures contract)),
                      length args==length (contractParameters contract)->do
                        xs<-mapM (go env) args
                        tell (Any True)
                        pure e {exprNode=CodeCall label captures xs}
                  _->mapChildrenM (go env) e
      _->mapChildrenM (go env) e
    safeCapture=safeCaptureIn contracts

-- Keeping an escaping closure binding while calling its captures directly
-- introduces another lexical use of those captures. Until callable-owner
-- evidence is preserved, permit manifest immutable data and values whose
-- construction proves they are static, capture-free closures. A function's
-- arrow type alone does not prove its environment unrestricted.
safeCaptureIn :: M.Map CodeId CodeContract -> M.Map BinderId (CodeId,[BinderId]) -> BinderId -> (Scheme,LShape) -> Bool
safeCaptureIn contracts env uid (scheme,shape)=not (isLin shape)
  && (plain (schemeType scheme) || case M.lookup uid env of
    Just (label,[]) -> case M.lookup label contracts of
      Just c->contractKind c==ClosureCode && null (contractCaptures c)
      _->False
    _->False)
  where
    schemeType (Forall _ _ ty)=ty
    plain ty=case ty of
      TC n->n `elem` ["Int","Bool","F32","F64","String","Unit"]
      TLayout _->True
      TTupT xs->all plain xs
      TRec row->fields row
      _->False
    fields RNil=True
    fields (RExt _ ty rest)=plain ty && fields rest
    fields (RV _)=False

-- The same resolution after the checked optimizer has run, where inlining
-- has brought a callable and its calls together. This is the whole of what
-- the erased specializer used to do to checked bodies, so nothing after
-- erasure resolves a call any more.
--
-- A binding goes with its calls when every use is a call that supplies
-- exactly what is still owed, directly, through an alias, or through a match
-- column that only binds it:
--   * a closure: each call is the call of its code with its captures;
--   * a linked function applied to fewer arguments than it takes: each call
--     is the full call. Arguments that are not local names are bound where
--     the application stood, so they are still evaluated once and there;
--   * a name for a function: each call is a call of the function.
-- Building any of these evaluates nothing, and the calls stay where they
-- were, so the captures are read exactly when the closure would have read
-- them. That holds whatever their type, a type variable or an owner
-- included, which is why a departing binding takes every capture along.
-- A closure that stays (it also escapes) keeps the stricter rule of
-- resolveCalls: its captures get a second lexical use, so only plain data
-- may be named again.
-- The Bool reports whether anything changed.
resolveKnownClosed :: TypeContext -> M.Map String Int -> ClosedFunction -> Either String (ClosedFunction,Bool)
resolveKnownClosed types arities input=mapClosedChanged types
  (\f->let (b,c)=rewrite (functionBody f) in Right (f {functionBody=b},c))
  (\f->let (b,c)=rewrite (codeBody f) in Right (f {codeBody=b},c)) input
  where
    contracts=closedContracts input
    rewrite body=let (b,Any c)=runWriter (go (M.empty,M.empty) body) in (b,c)
    value env e=case exprNode e of
      ClosureValue label captures->Just (label,captures,True)
      Var (Local uid)->M.lookup uid env
      Note x->value env x
      _->Nothing
    -- may the binding go: the code is known and every use in the body is a
    -- saturated call (or an alias or match column that itself goes)
    goes label captures uid body=case M.lookup label contracts of
      Just contract->length captures==length (contractCaptures contract)
        && calls (length (contractParameters contract)) uid body==uses uid body
      Nothing->False
    -- a function named by a global: naming it evaluates nothing, so a call
    -- through a local alias of it is a call of the global
    function env e=case exprNode e of
      Var (Global n _) -> case M.lookup n arities of
        Just k | k>0->Just e
        Just _->Nothing
        -- no linked definition: a primitive or foreign entry, a function
        -- exactly when its type is one
        Nothing | TFn _ _<-exprType e->Just e
        Nothing->Nothing
      Var (Local uid)->M.lookup uid (snd env)
      Note x->function env x
      _->Nothing
    -- a linked function applied to fewer arguments than it takes: the
    -- number still owed
    partial e=case applicationSpine e of
      (h,args@(_:_)) | Var (Global n _)<-exprNode h,Just k<-M.lookup n arities,length args<k->Just (k-length args)
      _->Nothing
    -- the partial application with every argument a local name, and the
    -- bindings (in evaluation order) that keep the others evaluated once,
    -- where the application stood
    holding :: Binder -> Expr -> (Expr,[(Binder,Expr)])
    holding b e=let (out,held)=hold (0::Int) e in (out,reverse held)
      where
        BinderId (Namespace space) serial=binderId b
        hold i x=case exprNode x of
          Apply fn arg->
            let (arg',mine)=case exprNode (unNote arg) of
                  Var (Local _)->(arg,[])
                  _->let c=Binder (BinderId (Namespace (space++"/partial/"++show serial)) i) (binderName b++".held."++show i)
                             (Forall [] [] (exprType arg)) (exprShape arg)
                     in (arg {exprNode=Var (Local (binderId c))},[(c,arg)])
                (fn',rest)=hold (i+1) fn
            in (x {exprNode=Apply fn' arg'},mine++rest)
          Note fn->let (fn',rest)=hold i fn in (x {exprNode=Note fn'},rest)
          _->(x,[])
    go :: (M.Map BinderId (CodeId,[BinderId],Bool),M.Map BinderId Expr) -> Expr -> Writer Any Expr
    go env@(closures,functions) e=case exprNode e of
      Let b rhs body->do
        rhs'<-go env rhs
        case (value closures rhs',function env rhs') of
          (Just (label,captures,parent),_)->do
            let leaves=parent && goes label captures (binderId b) body
                under flag=go (M.insert (binderId b) (label,captures,flag) closures,functions) body
                (gone,changed)=runWriter (under True)
            if leaves && uses (binderId b) gone==0 then tell changed >> tell (Any True) >> pure gone
            -- a use stayed after all: the closure is kept, and so are the
            -- calls its captures do not allow
            else (\body'->e {exprNode=Let b rhs' body'}) <$> under False
          (_,Just named)->do
            body'<-go (closures,M.insert (binderId b) named functions) body
            if uses (binderId b) body'==0 then tell (Any True) >> pure body'
            else pure e {exprNode=Let b rhs' body'}
          _ | Just rest<-partial rhs',calls rest (binderId b) body==uses (binderId b) body->do
            let (named,held)=holding b rhs'
                (gone,changed)=runWriter (go (closures,M.insert (binderId b) named functions) body)
            if uses (binderId b) gone==0 then tell changed >> tell (Any True)
              >> pure (foldr (\(c,x) rest->e {exprNode=Let c x rest}) gone held)
            else (\body'->e {exprNode=Let b rhs' body'}) <$> go env body
          _->(\body'->e {exprNode=Let b rhs' body'}) <$> go env body
      Apply {}->
        let (head',args)=applicationSpine e
        in case value closures head' of
          Just (label,captures,leaves)
            | Just contract<-M.lookup label contracts,
              length captures==length (contractCaptures contract),
              length args==length (contractParameters contract),
              and (zipWith (admitted leaves closures) captures (contractCaptures contract))->do
                xs<-mapM (go env) args
                tell (Any True)
                pure e {exprNode=CodeCall label captures xs}
          _ | Var (Local uid)<-exprNode head',Just named<-M.lookup uid functions->
                tell (Any True) >> renamed env named e
          _->mapChildrenM (go env) e
      Match style xs alts->do
        xs'<-mapM (go env) xs
        alts'<-mapM (alternative env xs) alts
        (ys,as)<-columns env xs xs' alts'
        pure e {exprNode=Match style ys as}
      MatchTail style xs alts fallback->do
        xs'<-mapM (go env) xs
        alts'<-mapM (alternative env xs) alts
        fallback'<-go env fallback
        (ys,as)<-columns env xs xs' alts'
        pure e {exprNode=MatchTail style ys as fallback'}
      _->mapChildrenM (go env) e
    -- a pattern that binds a known closure or function names it too
    alternative :: (M.Map BinderId (CodeId,[BinderId],Bool),M.Map BinderId Expr) -> [Expr] -> Alternative -> Writer Any Alternative
    alternative env@(closures,functions) xs (Alternative ps gs body)=do
      let named=[(binderId b,u) | length ps==length xs,(p,x)<-zip ps xs,Bind b<-[patNode p],Var (Local u)<-[exprNode (unNote x)]]
          env'=(foldr (\(b,u) m->maybe m (\v->M.insert b v m) (M.lookup u closures)) closures named,
                foldr (\(b,u) m->maybe m (\v->M.insert b v m) (M.lookup u functions)) functions named)
      gs'<-mapM (\g->case g of
        BoolGuard x->BoolGuard <$> go env' x
        PatternGuard p x->PatternGuard p <$> go env' x) gs
      Alternative ps gs' <$> go env' body
    -- a column whose argument is a known closure or function, matched only
    -- by wildcards and by binders nothing uses any more, is not matched
    columns :: (M.Map BinderId (CodeId,[BinderId],Bool),M.Map BinderId Expr) -> [Expr] -> [Expr] -> [Alternative] -> Writer Any ([Expr],[Alternative])
    columns (closures,functions) xs xs' alts=
      let n=length xs
          known x=case exprNode (unNote x) of
            Var (Local u)->maybe (M.member u functions) (\(_,_,leaves)->leaves) (M.lookup u closures)
            _->False
          idle i (Alternative ps gs body)=length ps==n && case patNode (ps!!i) of
            Wildcard->True
            Bind b->inAlternative (uses (binderId b)) (Alternative ps gs body)==0
            _->False
          bound i (Alternative ps _ _)=length ps==n && case patNode (ps!!i) of Bind _->True;_->False
          drop'=[i | (i,x)<-zip [0..] xs,known x,all (idle i) alts,any (bound i) alts]
          going=if length drop'==n then drop 1 drop' else drop'
          keep ys=[y | (i,y)<-zip [0..] ys,i `notElem` going]
      in if null going then pure (xs',alts)
         else tell (Any True) >> pure (keep xs',[Alternative (keep ps) gs body | Alternative ps gs body<-alts])
    inAlternative :: (Expr -> Int) -> Alternative -> Int
    inAlternative f (Alternative _ gs body)=f body+sum [f x | g<-gs,let x=case g of BoolGuard y->y;PatternGuard _ y->y]
    -- the application with its head replaced by the global it aliases
    renamed env named e=case exprNode e of
      Apply fn arg->(\fn' arg'->e {exprNode=Apply fn' arg'}) <$> renamed env named fn <*> go env arg
      Note fn->(\fn'->e {exprNode=Note fn'}) <$> renamed env named fn
      _->pure named
    admitted leaves env uid capture=
      leaves || safeCaptureIn contracts (M.map (\(l,cs,_)->(l,cs)) env) uid capture
    -- the uses of uid that a departing binding allows
    calls :: Int -> BinderId -> Expr -> Int
    calls arity uid e=case exprNode e of
      Apply {} | (h,args)<-applicationSpine e,Var (Local u)<-exprNode h,u==uid,length args==arity->
        1+sum (map (calls arity uid) args)
      Let b rhs body | Var (Local u)<-exprNode (unNote rhs),u==uid->
        (if calls arity (binderId b) body==uses (binderId b) body then 1 else 0)+calls arity uid body
      Match _ xs alts->matched xs alts+inside
      MatchTail _ xs alts _->matched xs alts+inside
      _->inside
      where
        inside=getSum (getConst (mapChildrenM (Const . Sum . calls arity uid) e))
        -- as a match argument: every alternative ignores it or binds a name
        -- that is itself only called
        matched xs alts=length [() | (i,x)<-zip [0..] xs,Var (Local u)<-[exprNode (unNote x)],u==uid,all (fine (length xs) i) alts]
        fine n i alt@(Alternative ps _ _)=length ps==n && case patNode (ps!!i) of
          Wildcard->True
          Bind b->inAlternative (calls arity (binderId b)) alt==inAlternative (uses (binderId b)) alt
          _->False
    uses uid e=here+getSum (getConst (mapChildrenM (Const . Sum . uses uid) e))
      where
        count=length . filter (==uid)
        here=case exprNode e of
          Var (Local u) | u==uid->1::Int
          ClosureValue _ cs->count cs
          CodeCall _ cs _->count cs
          JoinCall _ cs _->count cs
          _->0
