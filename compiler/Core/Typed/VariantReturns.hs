-- Variant returns on typed Core.
--
--     firstBig xs = case xs of Nil -> None | x :: r -> if x > 10 then Some x else firstBig r
--     look xs = case firstBig xs of Some v -> v + 1 | None -> 0
--
-- builds an Option only for the caller to test it and take it apart. A
-- function whose result is a small sum (`variantsOf`), and whose every result
-- is a constructor of that sum written in place, a call of another such
-- function (under a call region or not), or a failure, gets a private twin
-- `$worker.retN.$variant.NAME`: the same body, its calls in result position
-- going to the twins. N is one word for the discriminant plus the fields of
-- the sum's widest constructor. The name is the contract with lowering
-- (Core.Opt.PairReturns.productWorkerWidth): the twin answers N words in
-- registers and builds nothing. Codegen.LowerTyped writes them: the
-- discriminant (a Bool for a sum of two constructors, the constructor's
-- number otherwise), the constructor's fields, and zero for the words it has
-- no field in. A twin's result that comes through a call region's exit has
-- its words copied out of the region together.
--
-- A let of a call of such a function, whose local is read only as the
-- scrutinee of cases whose patterns are the sum's constructors or wildcards,
-- calls the twin (a site); so does a case written over such a call. The
-- call may be under a call region. LowerTyped reads the discriminant and
-- the fields from the words.
--
-- In typed Core the twin has the function's own type: the verifier checks
-- it as any closed code. Twins are made only where a site reaches them. This
-- is the last link stage: a local that constructor reuse writes a product
-- over (`ReuseCell`) holds a cell, and its call stays as it is.
module Core.Typed.VariantReturns
  (Variants(..),variantWidth,variantsOf,isVariantTwin,Leaf(..),Answer(..),answersClosed,admitted,sitesClosed,twinKey,twinsClosed,redirectClosed) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Walk
import Core.Typed.FieldWorkers (Callee(..),calleeOf,leaves,nodes,failing,unNote,fits)
import Core.Typed.ProductReturns (mapLeaves)
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Control.Monad (guard)
import Control.Monad.State.Strict
import Data.Graph (flattenSCC,stronglyConnComp)
import Data.List (foldl',isInfixOf,isPrefixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- A sum's type id and its constructors' numbers and field counts.
data Variants=Variants {variantTid :: Int,variantArities :: M.Map Int Int} deriving (Eq,Show)

variantWidth :: Variants -> Int
variantWidth (Variants _ vs)=1+maximum (M.elems vs)

-- The sum a type is, when its values may travel as words: not linear, more
-- than one constructor, one with fields, at most `most` words, and every
-- field an Int, Bool, Unit or String, or a type variable (a value that is
-- one tagged word). Core.Opt.ProductParameters' rule for private returns.
variantsOf :: TypeContext -> M.Map String (Int,Int,Int) -> Int -> Type -> Maybe Variants
variantsOf (TypeContext linears constructors) layouts most ty=do
  (TC owner,args)<-Just (typeSpine ty)
  guard (owner `notElem` linears)
  let mine=[(name,fs,declared) | (name,Forall _ _ t)<-M.toList constructors,let (fs,declared)=unroll t,
             (TC o,_)<-[typeSpine declared],o==owner]
  shapes<-mapM (\(name,fs,declared)->do
    (tid,v,k)<-M.lookup name layouts
    guard (k==length fs)
    bindings<-bind declared
    guard (all (scalar . substitute bindings) fs)
    pure (tid,v,k)) mine
  case shapes of
    (tid,_,_):_ | all (\(t,_,_)->t==tid) shapes->do
      let arities=M.fromList [(v,k) | (_,v,k)<-shapes]
          vs=Variants tid arities
      guard (M.size arities==length shapes && M.size arities>1 && any (>0) arities && variantWidth vs<=most)
      pure vs
    _->Nothing
  where
    (_,actuals)=typeSpine ty
    unroll (TFn a b)=let (as,r)=unroll b in (a:as,r)
    unroll t=([],t)
    -- a declaration's result names its parameters
    bind declared=case typeSpine declared of
      (_,params) | length params==length actuals,Just vars<-mapM variable params->Just (M.fromList (zip vars actuals))
      _->Nothing
    variable (TV v)=Just v
    variable _=Nothing
    substitute m t=case t of
      TV v->M.findWithDefault t v m
      TAp a b->TAp (substitute m a) (substitute m b)
      TFn a b->TFn (substitute m a) (substitute m b)
      TTupT ts->TTupT (map (substitute m) ts)
      _->t
    scalar t=case t of
      TC n->n `elem` ["Int","Bool","Unit","String"]
      TV _->True
      _->False

typeSpine :: Type -> (Type,[Type])
typeSpine t=go t []
  where go (TAp f a) args=go f (a:args)
        go h args=(h,args)

isVariantTwin :: String -> Bool
isVariantTwin name="$worker.ret" `isPrefixOf` name && ".$variant." `isInfixOf` name

label :: Callee -> String
label (DefinitionCallee n)=n
label (CodeCallee (CodeId n))=n

twinKey :: Variants -> Callee -> CodeId
twinKey vs callee=CodeId ("$worker.ret"++show (variantWidth vs)++".$variant."++label callee)

-- Where a result comes from: a constructor of the sum, or a call (its
-- argument and result types, to check it is an instance of the callee).
data Leaf=Constructed | Forward Callee [Type] Type deriving (Eq,Show)

-- An entry without captures: its types, its result's sum and, when every
-- result is a constructor of it, a call or a failure, those results.
data Answer=Answer {answerParameters :: [Type],answerResult :: Type,answerVariants :: Maybe Variants,answerLeaves :: Maybe [Leaf]}

entries :: ClosedFunction -> [(Callee,[Binder],Expr)]
entries input=(DefinitionCallee (functionName root),functionParameters root,functionBody root)
  :[(CodeCallee k,codeParameters c,codeBody c) | (k,c)<-M.toList (closedCode input),null (codeCaptures c),codeKind c==EntryCode]
  where root=closedRoot input

answersClosed :: TypeContext -> M.Map String (Int,Int,Int) -> Int -> ClosedFunction -> [(Callee,Answer)]
answersClosed types layouts most input=
  [(callee,Answer (map binderType ps) (exprType body) vs (do
      v<-vs
      guard (not (null ps) && all ordinary (nodes body))
      concat <$> mapM (leaf v) (leaves body)))
  | (callee,ps,body)<-entries input,let vs=variantsOf types layouts most (exprType body)]
  where
    leaf vs e
      | failing e=Just []
      | constructed vs (unNote e)=Just [Constructed]
      | otherwise=case exprNode (unNote e) of
          CallRegion x | Just (g,args)<-calleeOf (unNote x)->Just [Forward g (map exprType args) (exprType x)]
          _ | Just (g,args)<-calleeOf (unNote e)->Just [Forward g (map exprType args) (exprType e)]
          _->Nothing
    -- a constructor written in place, applied as a function, or written
    -- over a cell by reuse (the twin builds nothing, so it reuses nothing)
    constructed vs x=case exprNode x of
      Construct k xs->ofSum vs k (length xs)
      Var (Global k _)->ofSum vs k 0
      ReuseCell _ y->constructed vs (unNote y)
      Apply {} | Just (DefinitionCallee k,args)<-calleeOf x->ofSum vs k (length args)
      _->False
    ofSum (Variants tid arities) k n=case M.lookup k layouts of
      Just (t,v,_)->t==tid && M.lookup v arities==Just n
      Nothing->False
    -- the list-builder protocol names its own results
    ordinary e=case exprNode e of
      ListBuilder {}->False
      SetField {}->False
      _->True

-- The entries whose every result is a constructor of their sum, or a call
-- of an admitted entry of the same sum, and that make one somewhere. A loop
-- whose cycle has a planned region (`planned`, the plan's loop members) is
-- copied into the region's helpers at emission, and is left out with what
-- forwards to it.
admitted :: S.Set String -> M.Map Callee Answer -> M.Map Callee Variants
admitted planned answers=foldl' admit M.empty groups
  where
    -- a regioned loop is no candidate, so what forwards to it is not valid
    candidates=M.filterWithKey (\f _->not (regioned f)) results
    results=M.mapMaybe (\a->(,) <$> answerVariants a <*> answerLeaves a) answers
    calls f=[g | Forward g _ _<-maybe [] snd (M.lookup f results)]
    groups=map flattenSCC (stronglyConnComp [(f,f,[g | g<-calls f,M.member g candidates]) | f<-M.keys candidates])
    admit known names
      | all valid ends && any productive ends=foldl' (\m n->M.insert n (fst (candidates M.! n)) m) known names
      | otherwise=known
      where
        members=S.fromList names
        ends=[(n,l) | n<-names,l<-snd (candidates M.! n)]
        valid (_,Constructed)=True
        valid (n,Forward g actuals actual)=(g `S.member` members || M.member g known) && same n g
          && maybe False (\a->fits False (answerParameters a) (answerResult a) actuals actual) (M.lookup g answers)
        productive (_,Constructed)=True
        productive (_,Forward g _ _)=M.member g known
        same n g=(fst <$> M.lookup g candidates)==Just (fst (candidates M.! n))
    reachable f=go S.empty (calls f)
      where go seen []=seen
            go seen (g:rest) | g `S.member` seen=go seen rest
                             | otherwise=go (S.insert g seen) (calls g++rest)
    regioned f=f `S.member` there && any (\g->label g `S.member` planned) (f:[g | g<-S.toList there,f `S.member` reachable g])
      where there=reachable f

-- A call of an admitted entry, under a call region or not, whose arguments
-- and result are one instance of the entry's types.
callOf :: M.Map Callee Variants -> M.Map Callee Answer -> Expr -> Maybe (Callee,Variants,[Expr],Bool)
callOf known answers e=case exprNode (unNote e) of
  CallRegion x->(\(g,vs,args,_)->(g,vs,args,True)) <$> direct (unNote x)
  _->direct (unNote e)
  where
    direct x=do
      (g,args)<-calleeOf x
      vs<-M.lookup g known
      answer<-M.lookup g answers
      guard (length args==length (answerParameters answer)
        && fits False (answerParameters answer) (answerResult answer) (map exprType args) (exprType x))
      pure (g,vs,args,False)

-- A local read only as the scrutinee of cases whose patterns are the sum's
-- constructors or wildcards (directly or through another name for it), and
-- read at least once.
readable :: M.Map String (Int,Int,Int) -> Variants -> BinderId -> Expr -> Bool
readable layouts vs t body=any (mentions t) (nodes body) && ok (S.singleton t) body
  where
    ok xs e=case exprNode e of
      Var (Local u)->u `S.notMember` xs
      Let a rhs rest | named xs rhs->ok (S.insert (binderId a) xs) rest
      Match CaseMatch [s] alts | named xs s->all (alternative xs) alts
      MatchTail CaseMatch [s] alts k | named xs s->all (alternative xs) alts && ok xs k
      ClosureValue _ cs->not (any (`S.member` xs) cs)
      CodeCall _ cs args->not (any (`S.member` xs) cs) && all (ok xs) args
      JoinCall _ cs args->not (any (`S.member` xs) cs) && all (ok xs) args
      ReuseCell root x->root `S.notMember` xs && ok xs x
      _->all (ok xs) (children e)
    alternative xs (Alternative [p] gs arm)=pattern p && all (guarded xs) gs && ok xs arm
    alternative _ _=False
    guarded xs g=case g of
      BoolGuard x->ok xs x
      PatternGuard _ x->ok xs x
    pattern p=case patNode p of
      Wildcard->True
      ConstructorPattern k _->maybe False (\(tid,_,_)->tid==variantTid vs) (M.lookup k layouts)
      _->False
    named xs x=case exprNode (unNote x) of
      Var (Local u)->u `S.member` xs
      _->False
    mentions u x=case exprNode x of
      Var (Local v)->u==v
      _->False

children :: Expr -> [Expr]
children e=reverse (execState (mapChildrenM (\c->modify (c:) >> pure c) e) [])

-- A site: a let of a call of an admitted entry read only by such cases, or
-- a case written over such a call.
site :: M.Map String (Int,Int,Int) -> M.Map Callee Variants -> M.Map Callee Answer -> Expr -> Maybe (Callee,Variants)
site layouts known answers e=case exprNode e of
  Let t rhs body | Just (g,vs,_,_)<-callOf known answers (ticked rhs),readable layouts vs (binderId t) body->Just (g,vs)
  Match CaseMatch [s] alts | Just (g,vs,_,_)<-callOf known answers (ticked s),all (cases vs) alts->Just (g,vs)
  _->Nothing
  where
    cases vs (Alternative [p] _ _)=case patNode p of
      Wildcard->True
      ConstructorPattern k _->maybe False (\(tid,_,_)->tid==variantTid vs) (M.lookup k layouts)
      _->False
    cases _ _=False

-- The call under the entry ticks that inlining and tick batching put before
-- it (`let t = (tick; f x) in ...`), and a rewrite of that call in place.
ticked :: Expr -> Expr
ticked e=case exprNode e of
  Note x->ticked x
  Sequence a x | EntryTick<-exprNode (unNote a)->ticked x
  _->e

underTicks :: (Expr -> Expr) -> Expr -> Expr
underTicks f e=case exprNode e of
  Note x->e {exprNode=Note (underTicks f x)}
  Sequence a x | EntryTick<-exprNode (unNote a)->e {exprNode=Sequence a (underTicks f x)}
  _->f e

bodies :: ClosedFunction -> [Expr]
bodies input=functionBody (closedRoot input):map codeBody (M.elems (closedCode input))

-- The entries whose twins the sites of one closed function reach.
sitesClosed :: M.Map String (Int,Int,Int) -> M.Map Callee Variants -> M.Map Callee Answer -> ClosedFunction -> S.Set Callee
sitesClosed layouts known answers input=S.fromList [g | body<-bodies input,e<-nodes body,Just (g,_)<-[site layouts known answers e]]

-- A call of an admitted entry (under its region, if any) calls its twin,
-- where the twin is among `present`.
toTwin :: TypeContext -> M.Map Callee Variants -> M.Map Callee Answer -> (CodeId -> Bool) -> Expr -> Expr
toTwin (TypeContext linears _) known answers present e=case exprNode (unNote e) of
  CallRegion x | Just new<-call (unNote x)->e {exprNode=CallRegion new}
  _ | Just new<-call (unNote e)->new
  _->e
  where
    call x=do
      (g,vs,args,_)<-callOf known answers x
      let key=twinKey vs g
      guard (present key)
      pure (Expr (exprType x) (linShapeT linears (exprType x)) Generated Nothing (CodeCall key [] args))

-- Add the twins of the entries of one closed function that are wanted. Their
-- calls in result position reach the twins of this closed function only; the
-- rest of the image's twins do not exist yet (redirectClosed). The count is
-- the twins.
twinsClosed :: Namespace -> TypeContext -> M.Map Callee Variants -> M.Map Callee Answer -> S.Set Callee -> CodeLibrary -> ClosedFunction
  -> Either String (ClosedFunction,Int)
twinsClosed (Namespace ns) types known answers wanted library input
  | M.null twins=pure (input,0)
  | otherwise=do
      output<-rewriteClosed types (\root codes->Right (root,codes `M.union` twins)) (mergeClosedLibrary library input)
      pure (output,M.size twins)
  where
    owner=functionName (closedRoot input)
    space=Namespace (ns++"/variants/"++owner)
    chosen=[(callee,vs,ps,body) | (callee,ps,body)<-entries input,callee `S.member` wanted,
      Just vs<-[M.lookup callee known],twinKey vs callee `M.notMember` closedCode input]
    here=S.fromList [twinKey vs callee | (callee,vs,_,_)<-chosen]<>M.keysSet (closedCode input)
    twins=M.fromList (evalState (mapM twin chosen) 0)
    twin :: (Callee,Variants,[Binder],Expr) -> State Int (CodeId,CodeFunction)
    twin (callee,vs,ps,body)=do
      let originals=ps++allBinders body
      copies<-mapM (\b->do
        n<-get
        put (n+1)
        pure b {binderId=BinderId space n}) originals
      let renames=M.fromList (zip (map binderId originals) (map binderId copies))
          key=twinKey vs callee
          body'=mapLeaves (toTwin types known answers (`S.member` here)) (renameBinders renames body)
      pure (key,CodeFunction key EntryCode [] (take (length ps) copies) body')

-- The sites of one closed function call the twins, and its twins' calls in
-- result position reach the twins of the image (`library` holds them).
-- True: something changed.
redirectClosed :: TypeContext -> M.Map String (Int,Int,Int) -> M.Map Callee Variants -> M.Map Callee Answer -> CodeLibrary -> ClosedFunction -> Either String (ClosedFunction,Bool)
redirectClosed types layouts known answers library input
  | S.null (sitesClosed layouts known answers input) && not (any isTwin (M.keys (closedCode input)))=pure (input,False)
  | otherwise=do
      output<-rewriteClosed types (\root codes->Right (root {functionBody=go (functionBody root)},M.mapWithKey code codes)) merged
      pure (output,True)
  where
    merged=mergeClosedLibrary library input
    twinKeys=S.fromList [twinKey vs callee | (callee,vs)<-M.toList known]
    isTwin=(`S.member` twinKeys)
    present key=M.member key (closedCode input) || M.member key (closedImports merged)
    redirect=toTwin types known answers present
    code key c
      | isTwin key=c {codeBody=mapLeaves redirect (go (codeBody c))}
      | otherwise=c {codeBody=go (codeBody c)}
    go e=let e'=runIdentityChildren e in case site layouts known answers e' of
      Just _ | Let t rhs body<-exprNode e'->e' {exprNode=Let t (underTicks redirect rhs) body}
             | Match CaseMatch [s] alts<-exprNode e'->e' {exprNode=Match CaseMatch [underTicks redirect s] alts}
      _->e'
    runIdentityChildren e=evalState (mapChildrenM (pure . go) e) ()
