-- Field workers on typed Core (pipeline consolidation Step 5, slice 1;
-- docs/2026-12-05-PIPELINE-STEP-5-FIELD-WORKERS.md).
--
-- A function that rebuilds one product parameter at every recursive call
--     step (a, b) n = ... step (b, a + n) (n - 1) ...
-- allocates a tuple per turn only to take it apart again. It gets a private
-- worker that takes the fields in the parameter's place. The function itself
-- keeps its interface and becomes a wrapper: when the argument has the
-- worker's shape it calls the worker with the fields, otherwise it runs its
-- original body. Calls that build the product in place, in the worker and
-- anywhere else in the unit, pass the fields to the worker directly.
--
-- This replaces the erased optimizer's field workers, which read projections
-- and tag tests off erased Core. Here the shape comes from the product
-- written at a call and is checked against the parameter's type, and the
-- worker is checked code like any other (an EntryCode entry of its owner).
--
-- A parameter gets a worker when one product shape reaches it: built at its
-- own recursive calls, built at a call elsewhere in the image (directly, or
-- at a function that passes it straight on), or required by a worker it
-- hands the parameter to. A shape only callers build must stay in the worker
-- for every turn of a loop. Inside the worker every use of the
-- parameter must be one of: a match or pattern binding that takes it apart,
-- an alias, the product position of a call that has a worker, or the result
-- of the function, where it is built once from the fields. Anything else (a
-- capture, an unknown call) keeps the function as it is.
module Core.Typed.FieldWorkers
  (fieldWorkersClosed,redirectClosed,suppliedClosed,passedClosed,always,soleConstructors,blockedCallees,Callee(..),calleeLabel,Forward,Supplied,Product(..),Shape(..),
   calleeOf,leaves,nodes,failing,unNote,closedRow,fits,fieldsAt) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Walk
import Core.Typed.Verify (sameType)
import Core.Analysis (safePrimitives,safePrimitiveArity)
import Core.Identity
import Type.Syntax
import Type.Relation (instanceOf)
import Type.Substitution (variables)
import Ownership.TypeShape (linShapeT)
import Ownership.Shape (isLin)
import Control.Monad (zipWithM,foldM)
import Control.Monad.State.Strict
import Data.List (isPrefixOf,sort,sortOn)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- The native arity bound of a private entry (Codegen.IR.arityCeiling).
widest :: Int
widest=64

-- Product layers one function gives up in one pass over it.
deepest :: Int
deepest=8

-- A product a worker takes apart: a tuple, one constructor of a type, or a
-- record of a closed row (its fields in name order, the order of its layout).
data Shape=TupleShape | ConstructorShape String | RecordShape [String] deriving (Eq,Ord,Show)
-- Field types are read from the type of the value at each place: a function
-- and the calls of it name the same product at different instances.
data Product=Product {productShape :: Shape,productWidth :: Int} deriving (Eq,Ord,Show)

-- The field types of a product at a type, when the type is that product's.
fieldsAt :: M.Map String Scheme -> Product -> Type -> Maybe [Type]
fieldsAt constructors (Product shape width) actual=case shape of
  TupleShape | TTupT tys<-actual,length tys==width->Just tys
  ConstructorShape name | Just (Forall qs [] declared)<-M.lookup name constructors->do
    let (arguments,result)=unroll declared
    bindings<-match qs M.empty result actual
    if length arguments==width then Just (map (substitute bindings) arguments) else Nothing
  RecordShape names | Just fs<-closedRow actual,map fst fs==names->Just (map snd fs)
  _->Nothing
  where
    unroll (TFn a b)=let (as,r)=unroll b in (a:as,r)
    unroll t=([],t)
    match qs env (TV v) t | v `elem` qs=case M.lookup v env of
      Nothing->Just (M.insert v t env)
      Just old | sameType old t->Just env
      _->Nothing
    match qs env (TAp f a) (TAp g b)=match qs env f g >>= \env'->match qs env' a b
    match _ env a b | sameType a b=Just env
    match _ _ _ _=Nothing
    substitute env t=case t of
      TV v->M.findWithDefault t v env
      TAp a b->TAp (substitute env a) (substitute env b)
      TFn a b->TFn (substitute env a) (substitute env b)
      TTupT ts->TTupT (map (substitute env) ts)
      TRec row->TRec (rows env row)
      TLayout a->TLayout (substitute env a)
      _->t
    rows env row=case row of
      RExt n t rest->RExt n (substitute env t) (rows env rest)
      _->row

-- A function any code of the unit can name: a definition, or a code entry.
data Callee=DefinitionCallee String | CodeCallee CodeId deriving (Eq,Ord,Show)

calleeLabel :: Callee -> String
calleeLabel (DefinitionCallee name) = name
calleeLabel (CodeCallee (CodeId name)) = name

-- A wrapper: a call of the callee whose argument at `forwardAt` is this
-- product may call the worker with the fields instead.
data Forward=Forward {forwardKey :: CodeId,forwardAt :: Int,forwardArity :: Int,forwardProduct :: Product,
  forwardParameters :: [Type],forwardResult :: Type}

-- A call of a code entry is checked as one instance of its contract, where
-- an application is checked argument by argument. A call is turned into a
-- worker call only when its arguments and result are one instance of the
-- worker's types: every type and row variable of the worker's types may
-- stand for a type or a row (a record parameter open in its row, `{ dir :
-- String | q }`, takes a record with more fields). `rigid`: the entry has
-- captures, whose types fix the variables, so the types must be the
-- worker's own.
fits :: Bool -> [Type] -> Type -> [Type] -> Type -> Bool
fits rigid parameters result actuals actual
  | length parameters/=length actuals=False
  | rigid=and (zipWith sameType (result:parameters) (actual:actuals))
  | otherwise=instanceOf (Forall (S.toList types) (S.toList rows) template) (foldr TFn actual actuals)
  where
    template=foldr TFn result parameters
    (types,rows)=variables template
-- Products built in place at calls of a callee: by argument position, with
-- the number of arguments of the call.
type Supplied=M.Map (Callee,Int) [(Int,Product)]

-- How a function calls itself.
data Self=RootSelf String | CodeSelf CodeId

data Build=Build Int (M.Map CodeId CodeFunction) [(Callee,Forward)]

kids :: Expr -> [Expr]
kids e=reverse (execState (mapChildrenM (\c->modify (c:) >> pure c) e) [])

nodes :: Expr -> [Expr]
nodes e=e:concatMap nodes (kids e)

-- The fields of a record type with no row variable, in name order.
closedRow :: Type -> Maybe [(String,Type)]
closedRow t=case t of
  TRec row->sortOn fst <$> collect row
  _->Nothing
  where
    collect RNil=Just []
    collect (RExt n ty rest)=((n,ty):) <$> collect rest
    collect (RV _)=Nothing

-- A product value written in place.
built :: M.Map String Scheme -> Expr -> Maybe (Product,[Expr])
built constructors e=case exprNode x of
  -- fields are evaluated as written: taken in name order only when that is
  -- the written order, or when the order cannot be seen
  RecordValue fs | not (null fs),Just row<-closedRow (exprType x),map fst row==sort (map fst fs),
                   map fst fs==sort (map fst fs) || all (quiet . snd) fs->
    Just (Product (RecordShape (map fst row)) (length fs),map snd (sortOn fst fs))
  TupleValue xs | not (null xs)->Just (Product TupleShape (length xs),xs)
  Construct n xs | not (null xs)->Just (Product (ConstructorShape n) (length xs),xs)
  Apply {} | (h,args)<-applicationSpine x,Var (Global n _)<-exprNode h,Just k<-arity n,k>0,k==length args->
    Just (Product (ConstructorShape n) (length args),args)
  _->Nothing
  where
    x=unNote e
    arity name=case M.lookup name constructors of
      Just (Forall _ _ t)->Just (count t)
      Nothing->Nothing
    count (TFn _ t)=1+count t
    count _=0::Int

-- A record update of a named record is the record of its type with some
-- fields replaced and the others read from the base. The base is read once
-- per kept field, so it holds nothing linear.
updated :: [String] -> Expr -> Maybe (Product,Expr,[(String,Type,Maybe Expr)])
updated linears e=case exprNode x of
  PlannedUpdate base (UpdatePlan _ [UpdateBranch _ fs])
    | named (exprNode (unNote base)),Just row<-closedRow (exprType x),map fst row==map fst fs,
      not (isLin (linShapeT linears (exprType x))),sameType (exprType base) (exprType x),
      Just values<-mapM value fs->
        Just (Product (RecordShape (map fst row)) (length fs),unNote base,[(n,t,v) | ((n,t),v)<-zip row values])
  _->Nothing
  where
    x=unNote e
    -- a local, or a constant of the program
    named node=case node of
      Var (Local _)->True
      Var (Global _ (Forall [] [] _))->True
      _->False
    value (_,f)=case f of
      KeepField->Just Nothing
      ReplaceField y->Just (Just y)
      NestedUpdate _->Nothing

-- The product a value is, when it shows: built in place, or such an update.
shaped :: [String] -> M.Map String Scheme -> Expr -> Maybe Product
shaped linears constructors e=case built constructors e of
  Just (pr,_)->Just pr
  Nothing->(\(pr,_,_)->pr) <$> updated linears e

-- A call that names its callee, with its arguments.
calleeOf :: Expr -> Maybe (Callee,[Expr])
calleeOf e=case exprNode e of
  Apply {} | (h,args)<-applicationSpine e,Var (Global n _)<-exprNode h->Just (DefinitionCallee n,args)
  CodeCall k [] args->Just (CodeCallee k,args)
  _->Nothing

-- A value that evaluating changes nothing and that may be written twice.
atom :: Expr -> Bool
atom e=case exprNode (unNote e) of
  Var (Local _)->True
  IntValue _->True
  BoolValue _->True
  StringValue _->True
  _->False

-- A value whose evaluation shows at most as an arithmetic trap: an atom, or
-- scalar arithmetic over such values. Two of them may be evaluated in either
-- order; the fusion rules move the same calls (Core.Typed.FusionSafety, the
-- ordinary judgement over Core.Analysis.safePrimitives).
quiet :: Expr -> Bool
quiet e
  | atom e=True
  | otherwise=case exprNode x of
      RecordField base [_] | Var (Local _)<-exprNode (unNote base),
                             not (isLin (exprShape base)), scalar x->True
      Apply {} | (h,args)<-applicationSpine x,Var (Global n _)<-exprNode (unNote h)->
        n `elem` safePrimitives && safePrimitiveArity n==Just (length args) && all scalar (x:args) && all quiet args
      _->False
  where
    x=unNote e
    scalar y=case exprType y of
      TC n->n `elem` ["Int","Bool","F64","F32"]
      _->False

-- The values an expression may end in.
leaves :: Expr -> [Expr]
leaves e=case exprNode e of
  Let _ _ rest->leaves rest
  LetPattern _ _ rest->leaves rest
  Sequence _ b->leaves b
  Note x->leaves x
  If _ a b->leaves a++leaves b
  MatchTail _ _ alts fallback->concat [leaves arm | Alternative _ _ arm<-alts]++leaves fallback
  Match _ _ alts->concat [leaves arm | Alternative _ _ arm<-alts]
  _->[e]

failing :: Expr -> Bool
failing e=case exprNode (unNote e) of Fail _->True;_->False

bodies :: ClosedFunction -> [Expr]
bodies input=functionBody (closedRoot input):map codeBody (M.elems (closedCode input))

-- Products built at the calls of one closed function.
suppliedClosed :: TypeContext -> ClosedFunction -> Supplied
suppliedClosed (TypeContext linears constructors) input=M.fromListWith (++)
  [((callee,i),[(length args,pr)]) | body<-bodies input,e<-nodes body,Just (callee,args)<-[calleeOf e],
    (i,a)<-zip [0..] args,leaf<-leaves a,Just pr<-[shaped linears constructors leaf]]

-- The constructors that are the only one of their type.
soleConstructors :: TypeContext -> S.Set String
soleConstructors (TypeContext _ constructors)=S.fromList [n | [n]<-M.elems byType]
  where
    byType=M.fromListWith (++) [(t,[n]) | (n,Forall _ _ ty)<-M.toList constructors,Just t<-[home ty]]
    home ty=case ty of
      TFn _ rest->home rest
      TAp f _->home f
      TC t->Just t
      _->Nothing

-- A shape every value of its type has: a tuple, a record, the only
-- constructor of a type. Any other constructor is one of several.
always :: S.Set String -> Product -> Bool
always sole pr=case productShape pr of
  ConstructorShape n->n `S.member` sole
  _->True

-- Where a function passes a parameter on as it is, what reaches the
-- parameter reaches the callee: (function, position, arity) to the same of
-- the callee.
passedClosed :: ClosedFunction -> [((Callee,Int,Int),(Callee,Int,Int))]
passedClosed input=
  [((from,i,length ps),(callee,j,length args)) | (from,ps,body)<-entries,(i,p)<-zip [0..] ps,
    e<-nodes body,Just (callee,args)<-[calleeOf e],(j,a)<-zip [0..] args,leaf<-leaves a,
    Var (Local u)<-[exprNode (unNote leaf)],u==binderId p]
  where
    root=closedRoot input
    entries=(DefinitionCallee (functionName root),functionParameters root,functionBody root)
      :[(CodeCallee k,codeParameters c,codeBody c) | (k,c)<-M.toList (closedCode input),null (codeCaptures c)]

-- Functions the vector planner reads as callbacks keep their bodies: its
-- kernels are derived from the callback as written, not from a wrapper.
-- A callback is anything named inside a vector operation, and what it calls.
blockedCallees :: [ClosedFunction] -> S.Set Callee
blockedCallees inputs=close roots
  where
    table=M.fromList (concat [(DefinitionCallee (functionName (closedRoot f)),functionBody (closedRoot f))
      :[(CodeCallee k,codeBody c) | (k,c)<-M.toList (closedCode f)] | f<-inputs])
    named e=[c | x<-nodes e,c<-reference x,c `M.member` table]
    reference x=case exprNode x of
      Var (Global n _)->[DefinitionCallee n]
      ClosureValue k _->[CodeCallee k]
      CodeCall k _ _->[CodeCallee k]
      JoinCall k _ _->[CodeCallee k]
      _->[]
    roots=S.fromList [c | body<-M.elems table,e<-nodes body,vector e,arg<-kids e,c<-named arg]
    vector e=case exprNode e of
      VectorBuild {}->True
      VectorReadPair {}->True
      Apply {} | (h,_)<-applicationSpine e,Var (Global n _)<-exprNode h->"Vector.Lin." `isPrefixOf` n
      _->False
    close seen=
      let next=seen `S.union` S.fromList [c | f<-S.toList seen,Just body<-[M.lookup f table],c<-named body]
      in if S.size next==S.size seen then seen else close next

codeName :: CodeId -> String
codeName (CodeId name)=name

-- What a worker body knows about the parameter it replaced.
data Inside=Inside
  { inP :: BinderId,inType :: Type,inProduct :: Product,inFields :: [Binder],
    inSelf :: Expr -> Maybe [Expr],inKey :: CodeId,inCaptures :: [BinderId],inAt :: Int,
    inParameters :: [Type],inResult :: Type }

newtype Rewrite s a = Rewrite { runRewrite :: s -> (Maybe a, s) }

instance Functor (Rewrite s) where
  fmap f (Rewrite g) = Rewrite (\s -> case g s of
    (Just a, s') -> (Just (f a), s')
    (Nothing, s') -> (Nothing, s'))

instance Applicative (Rewrite s) where
  pure a = Rewrite (\s -> (Just a, s))
  Rewrite ff <*> Rewrite fa = Rewrite (\s -> case ff s of
    (Nothing, s') -> (Nothing, s')
    (Just f, s') -> case fa s' of
      (Nothing, s'') -> (Nothing, s'')
      (Just a, s'') -> (Just (f a), s''))

instance Monad (Rewrite s) where
  Rewrite fa >>= k = Rewrite (\s -> case fa s of
    (Nothing, s') -> (Nothing, s')
    (Just a, s') -> runRewrite (k a) s')

failR :: Rewrite s a
failR = Rewrite (\s -> (Nothing, s))

liftMaybe :: Maybe a -> Rewrite s a
liftMaybe (Just a) = pure a
liftMaybe Nothing = failR

liftState :: State s a -> Rewrite s a
liftState st = Rewrite (\s -> let (a, s') = runState st s in (Just a, s'))

tryRewrite :: Rewrite s a -> Rewrite s (Maybe a)
tryRewrite (Rewrite g) = Rewrite (\s -> case g s of
  (Just a, s') -> (Just (Just a), s')
  (Nothing, _) -> (Just Nothing, s))

-- Rewrite a body so that calls reach workers with fields. With `Inside`, the
-- body is a worker's: its parameter is the known product. Nothing: a use of
-- the parameter this pass does not take apart (never without `Inside`).
rewriteBody :: (String -> Type -> State s Binder) -> [String] -> M.Map String Scheme -> M.Map Callee Forward -> Maybe Inside -> Expr -> Rewrite s Expr
rewriteBody fresh linears constructors forwards inside=walk tailLeaf id
  where
    gen ty node=Expr ty (linShapeT linears ty) Generated Nothing node
    ref b=gen (binderType b) (Var (Local (binderId b)))
    fields=maybe [] inFields inside
    fieldRefs=map ref fields
    width=length fields
    isP e=case (inside,exprNode (unNote e)) of
      (Just k,Var (Local u))->u==inP k
      _->False
    -- A product written in place; inside a worker also an update of the
    -- parameter itself: its fields, some replaced.
    builtIn x=case built constructors x of
      Just found->Just found
      Nothing->case updated linears x of
        Just (pr,base,fs)
          | isP base->case inside of
              Just k | own base,pr==inProduct k->Just (pr,[maybe (ref f) id v | ((_,_,v),f)<-zip fs fields])
              _->Nothing
          | otherwise->Just (pr,[maybe (gen t (RecordField base [n])) id v | (n,t,v)<-fs])
        Nothing->Nothing
    -- The parameter is replaced only where the value has the parameter's own
    -- type: an alias named at another instance keeps the function as it is.
    own e=case inside of Just k->sameType (exprType e) (inType k);Nothing->False
    inner=walk innerLeaf id
    innerLeaf e
      | isP e=failR
      | otherwise=callOr e
    -- The result of the function is the one place the whole value is built.
    tailLeaf e
      | isP e,Just k<-inside=if not (own e) then failR else pure (let x=unNote e in x {exprNode=case productShape (inProduct k) of
          TupleShape->TupleValue fieldRefs
          ConstructorShape n->Construct n fieldRefs
          RecordShape names->RecordValue (zip names fieldRefs)})
      | otherwise=callOr e
    callOr e=case exprNode e of
      -- a field of the parameter is the field
      RecordField x (name:rest) | isP x->case inside of
        Just k | own x,RecordShape names<-productShape (inProduct k),Just f<-lookup name (zip names fields)->
          pure (if null rest then e {exprNode=Var (Local (binderId f))} else e {exprNode=RecordField (ref f) rest})
        _->failR
      PlannedUpdate base _ | isP base->case (inside,updated linears e) of
        (Just k,Just (pr,_,fs)) | own base,pr==inProduct k->do
          values<-mapM (\((n,_,v),f)->(,) n <$> maybe (pure (ref f)) inner v) (zip fs fields)
          pure e {exprNode=RecordValue values}
        _->failR
      _->case target e of
        Just (key,caps,j,pr,contract,args)->do
          res<-tryRewrite (call e key caps j pr contract args)
          case res of
            Just done->pure done
            Nothing | any isP (kids e)->failR
                    | otherwise->mapChildrenM inner e
        Nothing | any isP (kids e)->failR
                | otherwise->mapChildrenM inner e
    target e
      | Just k<-inside,Just args<-inSelf k e=Just (inKey k,inCaptures k,inAt k,inProduct k,(inParameters k,inResult k),args)
      | Just (callee,args)<-calleeOf e,Just fw<-M.lookup callee forwards,length args==forwardArity fw=
          Just (forwardKey fw,[],forwardAt fw,forwardProduct fw,(forwardParameters fw,forwardResult fw),args)
      | otherwise=Nothing
    -- Single-path expression (no branching): non-atom arguments after the
    -- product position run once, right after it.
    straight x=case exprNode x of
      Note y->straight y
      Let _ _ rest->straight rest
      LetPattern _ _ rest->straight rest
      Sequence _ rest->straight rest
      If {}->False
      Match {}->False
      MatchTail {}->False
      _->True
    -- failR: this call stays the call it is.
    call e key caps j pr (parameters,result) args=
      let arg=args!!j
          mine=case inside of Just k->pr==inProduct k;Nothing->False
          -- A helper result has to be evaluated once at this argument's
          -- position. Bind its fields here so ProductReturns can select
          -- the private return convention later, after region placement.
          helper x=case (inside,calleeOf x,productShape pr) of
            (Just k,Just _,shape) | key==inKey k, mine, own x,not (isLin (exprShape x)),
                shape==TupleShape || isRecord shape->True
            _->False
          isRecord (RecordShape _)=True
          isRecord _=False
          splits x=(isP x && mine && own x) || maybe False ((==pr) . fst) (builtIn x)
          retag x=x {exprType=exprType e,exprShape=exprShape e}
          attempt=do
            before<-mapM inner (take j args)
            after<-mapM inner (drop (j+1) args)
            let to bs xs=let sent=bs++xs++after in
                  if fits (not (null caps)) parameters result (map exprType sent) (exprType e)
                    then liftMaybe (again e {exprNode=CodeCall key caps sent}) else failR
                direct bs x
                  | isP x=to bs fieldRefs
                  | Just (_,xs)<-builtIn x=mapM inner xs >>= to bs
                  | helper x=do
                      rhs<-inner x
                      bs'<-mapM (liftState . fresh "result" . binderType) fields
                      pat<-case productShape pr of
                        RecordShape ns->pure (RecordPattern (zip ns bs'))
                        TupleShape->pure (TuplePattern [Pattern (binderType b) "" (Bind b) | b<-bs'])
                        _->failR
                      rest<-to bs (map ref bs')
                      pure (gen (exprType e) (LetPattern (Pattern (exprType x) "" pat) rhs rest))
                  | otherwise=failR
                leaf bs x
                  | failing x=pure (retag (unNote x))
                  | otherwise=direct bs x
            if splits arg then direct before arg
            else if not (all atom after || straight arg) then failR
            else do
              -- Hoist non-atom arguments before the product position so
              -- left-to-right evaluation order is preserved with zero duplication.
              (bindings,beforeAtoms)<-foldM (\(bs,as) b->if atom b then pure (bs,as++[b]) else do
                t<-liftState (fresh "arg" (exprType b))
                pure (bs++[(t,b)],as++[ref t])) ([],[]) before
              pushed<-walk (leaf beforeAtoms) retag arg
              pure (foldr (\(t,b) rest->gen (exprType e) (Let t b rest)) pushed bindings)
          pushes=any (\x->splits x || helper x) (leaves arg) && all (\x->splits x || helper x || failing x) (leaves arg)
      in if splits arg || pushes then attempt else failR
    -- a worker reached with a product for its own worker
    again e=case exprNode e of
      CodeCall k [] args | Just fw<-M.lookup (CodeCallee k) forwards,length args==forwardArity fw,
                           Just (pr,xs)<-builtIn (args!!forwardAt fw),pr==forwardProduct fw,
                           let sent=take (forwardAt fw) args++xs++drop (forwardAt fw+1) args,
                           fits False (forwardParameters fw) (forwardResult fw) (map exprType sent) (exprType e)->
        again e {exprNode=CodeCall (forwardKey fw) [] sent}
      _->Just e
    over r node=r {exprNode=node}
    -- Follow the positions an expression's value comes from; `leaf` decides
    -- the ends, `retag` gives the nodes on the way the type of the new ends.
    walk leaf retag e=case exprNode e of
      Let b rhs rest
        | isP rhs,Just k<-inside->if sameType (binderType b) (inType k) && own rhs
            then walk leaf retag (renameUses (M.singleton (binderId b) (inP k)) rest) else failR
        | otherwise->do
            rhs'<-inner rhs
            rest'<-walk leaf retag rest
            pure (retag e {exprNode=Let b rhs' rest'})
      LetPattern pat rhs rest
        | isP rhs->do
            (renames,nested)<-if own rhs then liftMaybe (bound pat) else failR
            rest'<-walk leaf retag (renameUses renames rest)
            pure (foldr (\(q,f) r->over r (LetPattern q (ref f) r)) rest' nested)
        | otherwise->do
            rhs'<-inner rhs
            rest'<-walk leaf retag rest
            pure (retag e {exprNode=LetPattern pat rhs' rest'})
      Sequence a b->do
        a'<-inner a
        b'<-walk leaf retag b
        pure (retag e {exprNode=Sequence a' b'})
      Note x->(\x'->retag e {exprNode=Note x'}) <$> walk leaf retag x
      If c a b->do
        c'<-inner c
        a'<-walk leaf retag a
        b'<-walk leaf retag b
        pure (retag e {exprNode=If c' a' b'})
      MatchTail style args alts fallback->do
        fallback'<-walk leaf retag fallback
        match (\st as xs->MatchTail st as xs fallback') style (Just fallback') args alts
      Match style args alts->match Match style Nothing args alts
      _->leaf e
      where
        match build style fallback args alts
          | any isP args=if not (all own (filter isP args)) then failR else do
              let wide=not (all simpleAlternative alts)
              alts'<-concat <$> mapM (alternative wide) alts
              let args'=concat [if isP a then (if wide then fieldRefs else take 1 fieldRefs) else [a] | a<-args]
              case alts' of
                []->liftMaybe fallback
                Alternative pats [] arm:_ | all blank pats->pure arm
                -- a case has one scrutinee: over several fields it is a clause match
                _->pure (retag e {exprNode=build (if length args'==1 then style else FunctionMatch (maybe "" (codeName . inKey) inside)) args' alts'})
          | otherwise=do
              args'<-mapM inner args
              alts'<-mapM (\(Alternative pats guards arm)->Alternative pats <$> mapM (guarded M.empty) guards <*> walk leaf retag arm) alts
              pure (retag e {exprNode=build style args' alts'})
          where
            simpleAlternative (Alternative pats _ _)=and [simple q | (a,q)<-zip args pats,isP a]
            alternative wide (Alternative pats guards arm)=do
              steps<-liftMaybe (zipWithM (\a q->if isP a then position wide q else pure (Just ([q],M.empty))) args pats)
              case sequence steps of
                Nothing->pure []
                Just done->do
                  let renames=M.unions (map snd done)
                  guards'<-mapM (guarded renames) guards
                  arm'<-walk leaf retag (renameUses renames arm)
                  pure [Alternative (concatMap fst done) guards' arm']
        guarded renames g=case g of
          BoolGuard x->BoolGuard <$> inner (renameUses renames x)
          PatternGuard q x->PatternGuard q <$> inner (renameUses renames x)
    blank q=case patNode q of Wildcard->True;_->False
    blanks wide=[Pattern (binderType f) "_" Wildcard | f<-if wide then fields else take 1 fields]
    shapeOf=maybe TupleShape (productShape . inProduct) inside
    -- the fields a pattern on the parameter names, or Nothing
    subpatterns q=case (patNode q,shapeOf) of
      (TuplePattern qs,TupleShape) | length qs==width->Just qs
      (ConstructorPattern n qs,ConstructorShape m) | n==m,length qs==width->Just qs
      -- a record pattern names some fields; the others are not looked at
      (RecordPattern bs,RecordShape names) | all ((`elem` names) . fst) bs->
        Just [case lookup n bs of
          Just b->Pattern (binderType b) "" (Bind b)
          Nothing->Pattern (binderType f) "_" Wildcard | (n,f)<-zip names fields]
      _->Nothing
    other q=case (patNode q,shapeOf) of
      (ConstructorPattern n _,ConstructorShape m)->n/=m
      _->False
    plain q f=case patNode q of
      Wildcard->True
      Bind b->sameType (binderType b) (binderType f)
      _->False
    simple q=case patNode q of
      Wildcard->True
      Bind _->True
      _ | other q->True
        | Just qs<-subpatterns q->and (zipWith plain qs fields)
        | otherwise->False
    -- A pattern on the parameter in a match. The inner Nothing: this
    -- alternative names another constructor and can never match.
    position wide q=case patNode q of
      Wildcard->Just (Just (blanks wide,M.empty))
      Bind b | Just k<-inside,sameType (binderType b) (inType k)->Just (Just (blanks wide,M.singleton (binderId b) (inP k)))
      _ | other q->Just Nothing
        | Just qs<-subpatterns q->
            if wide then (if and (zipWith (\s f->sameType (patType s) (binderType f)) qs fields) then Just (Just (qs,M.empty)) else Nothing)
            else (\renames->Just (blanks False,renames)) <$> named qs
        | otherwise->Nothing
    named qs=M.unions <$> zipWithM (\q f->case patNode q of
      Wildcard->Just M.empty
      Bind b | sameType (binderType b) (binderType f)->Just (M.singleton (binderId b) (binderId f))
      _->Nothing) qs fields
    -- A pattern binding of the parameter: the renames of its plain fields,
    -- and the fields that are taken apart further.
    bound q=case patNode q of
      Wildcard->Just (M.empty,[])
      Bind b | Just k<-inside,sameType (binderType b) (inType k)->Just (M.singleton (binderId b) (inP k),[])
      _->do
        qs<-subpatterns q
        steps<-zipWithM (\s f->case patNode s of
          Wildcard->Just (M.empty,[])
          Bind b | sameType (binderType b) (binderType f)->Just (M.singleton (binderId b) (binderId f),[])
          _ | sameType (patType s) (binderType f)->Just (M.empty,[(s,f)])
            | otherwise->Nothing) qs fields
        pure (M.unions (map fst steps),concatMap snd steps)

-- The workers made (none: the input is returned as it is), by the callee
-- they stand behind when other code of the unit can call them.
fieldWorkersClosed :: Namespace -> TypeContext -> S.Set String -> S.Set Callee -> M.Map Callee Forward -> CodeLibrary -> Supplied -> ClosedFunction
  -> Either String (ClosedFunction,Int,[(Callee,Forward)])
fieldWorkersClosed (Namespace ns) types@(TypeContext linears constructors) sole blocked forwards library supplied input=do
  let ((root,codes),Build _ added published)=runState run (Build start M.empty [])
  if M.null added then pure (input,0,[]) else do
    -- a worker may call the worker of a function in another definition
    output<-rewriteClosed types (\_ _->Right (root,codes `M.union` added)) (mergeClosedLibrary library input)
    pure (output,M.size added,published)
  where
    owner=functionName (closedRoot input)
    space=ns++"/fields/"++owner
    -- earlier rounds of this pass named binders in the same space
    start=1+maximum (0:[n | b<-everyBinder,BinderId (Namespace s) n<-[binderId b],s==space])
    everyBinder=concat [functionParameters f++allBinders (functionBody f) | f<-closedRoot input:map codeAsFunction (M.elems (closedCode input))]
    gen ty node=Expr ty (linShapeT linears ty) Generated Nothing node
    ref b=gen (binderType b) (Var (Local (binderId b)))
    fresh :: String -> Type -> State Build Binder
    fresh stem ty=do
      Build n cs fs<-get
      put (Build (n+1) cs fs)
      pure (Binder (BinderId (Namespace space) n) ("$fields_"++show n++"."++stem)
        (Forall [] [] ty) (linShapeT linears ty))
    run=do
      root<-if DefinitionCallee owner `S.member` blocked then pure (closedRoot input)
        else rounds deepest (RootSelf owner) [] (closedRoot input)
      codes<-M.traverseWithKey (\key c->if CodeCallee key `S.member` blocked then pure c else do
        f<-rounds deepest (CodeSelf key) (codeCaptures c) (Function (label key) (codeParameters c) (codeBody c))
        pure c {codeBody=functionBody f}) (closedCode input)
      pure (root,codes)
    label (CodeId n)=n
    -- One parameter at a time; the worker made for one is tried again for
    -- the next (a second tuple, a tuple inside a field). Every round removes
    -- one product layer of one parameter.
    rounds :: Int -> Self -> [Binder] -> Function -> State Build Function
    rounds left self captures fn
      | left<=0=pure fn
      | otherwise=do
          made<-attempt self captures fn
          case made of
            Nothing->pure fn
            Just (wrapper,worker)->do
              again<-rounds (left-1) (CodeSelf (codeId worker)) (codeCaptures worker)
                (Function (label (codeId worker)) (codeParameters worker) (codeBody worker))
              modify (\(Build n cs fs)->Build n (M.insert (codeId worker) worker {codeBody=functionBody again} cs) fs)
              pure wrapper
    attempt :: Self -> [Binder] -> Function -> State Build (Maybe (Function,CodeFunction))
    attempt self captures fn=do
      Build _ made _<-get
      let key=CodeId ("$worker.fields."++functionName fn)
      if key `M.member` closedCode input || key `M.member` made || not (all ordinary (nodes (functionBody fn)))
        then pure Nothing else first key (zip [0..] (functionParameters fn))
      where
        first _ []=pure Nothing
        first key ((i,p):rest)=do
          made<-candidate self captures fn key i p
          case made of
            Nothing->first key rest
            done->pure done
    -- the list-builder protocol names its own parameters: leave it alone
    ordinary e=case exprNode e of
      ListBuilder {}->False
      SetField {}->False
      _->True
    -- (a code entry calls itself with its own captures)
    selfCall self mine arity e=case (self,exprNode e) of
      (RootSelf name,Apply {}) | (h,args)<-applicationSpine e,Var (Global n _)<-exprNode h,n==name,length args==arity->Just args
      (CodeSelf key,CodeCall k caps args) | k==key,caps==mine,length args==arity->Just args
      (CodeSelf key,JoinCall k caps args) | k==key,caps==mine,length args==arity->Just args
      _->Nothing

    candidate :: Self -> [Binder] -> Function -> CodeId -> Int -> Binder -> State Build (Maybe (Function,CodeFunction))
    candidate self captures fn key i p=do
      Build _ made _<-get
      case products of
        [pr] | Just declared<-fieldsAt constructors pr (binderType p),productWidth pr>=1,
               let fieldTypes=zipWith (\k t->case seenAs pr k of ty:_->ty;[]->t) [0..] declared,
               length ps-1+productWidth pr+length captures<=widest,
               not (null recursive && null handed) || (apart && stays pr && not (strays made))->make pr fieldTypes
        _->pure Nothing
      where
        ps=functionParameters fn
        body=functionBody fn
        mine=map binderId captures
        everywhere=nodes body
        -- the parameter under its other names
        names=grow (S.singleton (binderId p))
        grow seen=
          let next=seen `S.union` S.fromList [binderId b | e<-everywhere,Let b rhs _<-[exprNode e],
                Var (Local u)<-[exprNode (unNote rhs)],u `S.member` seen]
          in if S.size next==S.size seen then seen else grow next
        isP e=case exprNode (unNote e) of Var (Local u)->u `S.member` names;_->False
        -- every way a product reaches this parameter agrees on one shape
        products=dedupe (recursive++handed++given)
        recursive=[pr | e<-everywhere,Just args<-[selfCall self mine (length ps) e],leaf<-leaves (args!!i),
          Just pr<-[shaped linears constructors leaf]]
        handed=[forwardProduct fw | e<-everywhere,Just (callee,args)<-[calleeOf e],Just fw<-[M.lookup callee forwards],
          length args==forwardArity fw,any (\x->isP x || basedOnP x) (leaves (args!!forwardAt fw))]
        basedOnP x=case updated linears x of Just (_,base,_)->isP base;Nothing->False
        given=case here of
          Just callee->[pr | (n,pr)<-M.findWithDefault [] (callee,i) supplied,n==length ps]
          Nothing->[]
        here=case (self,captures) of
          (RootSelf name,[])->Just (DefinitionCallee name)
          (CodeSelf code,[])->Just (CodeCallee code)
          _->Nothing
        -- a product only callers build is worth a worker when the body takes it apart
        apart=or [case exprNode e of
          MatchTail _ args _ _->any isP args
          Match _ args _->any isP args
          LetPattern _ rhs _->isP rhs
          RecordField x _->isP x
          PlannedUpdate {}->basedOnP e
          _->False | e<-everywhere]
        -- A product only callers build must reach every turn of a loop: a
        -- worker that hands the next turn back to the general entry is one
        -- turn of the loop copied out, and the next round would copy another.
        stays pr=and [isP x || failing x || shaped linears constructors x==Just pr ||
            (sameType (binderType p) (exprType x) && maybe False (const True) (calleeOf x)) |
          e<-everywhere,Just args<-[selfCall self mine (length ps) e],x<-leaves (args!!i)]
        strays made=or [case exprNode e of
          Var (Global n _)->n==owner && not root
          CodeCall k _ _->family made k
          JoinCall k _ _->family made k
          ClosureValue k _->family made k
          _->False | e<-everywhere]
        root=case self of RootSelf _->True;CodeSelf _->False
        family made k=Just k/=own && "$worker.fields." `isPrefixOf` label k && (k `M.member` closedCode input || k `M.member` made)
        own=case self of CodeSelf k->Just k;RootSelf _->Nothing
        -- A constructor may hold fields whose types its own type does not
        -- fix. The body names them at the instance its patterns chose: the
        -- worker's fields take the type of the first pattern on each.
        seenAs pr k=[patType (qs!!k) | q<-taken,Just qs<-[inner pr q],length qs==productWidth pr]
        inner pr q=case (patNode q,productShape pr) of
          (ConstructorPattern n qs,ConstructorShape m) | n==m->Just qs
          _->Nothing
        taken=concat [case exprNode e of
          MatchTail _ args alts _->[q | Alternative qs _ _<-alts,(a,q)<-zip args qs,isP a]
          Match _ args alts->[q | Alternative qs _ _<-alts,(a,q)<-zip args qs,isP a]
          LetPattern q rhs _ | isP rhs->[q]
          _->[] | e<-everywhere]
        dedupe []=[]
        dedupe (x:xs)=x:dedupe (filter (/=x) xs)
        make pr fieldTypes=do
          before<-get
          fields<-zipWithM (\k ty->fresh (binderName p++".f"++show (k::Int)) ty) [0..] fieldTypes
          -- the worker's own copy of every binder
          let originals=captures++ps++allBinders body
          copies<-mapM (\b->do c<-fresh (binderName b) (binderType b);pure c {binderScheme=binderScheme b,binderShape=binderShape b}) originals
          let renames=M.fromList (zip (map binderId originals) (map binderId copies))
              spellings=M.fromList [(binderId c,binderName c) | c<-copies]
              copied=M.fromList (zip (map binderId originals) copies)
              copyOf b=M.lookup (binderId b) copied
              body0=renameBinderNames spellings (renameBinders renames body)
          case (traverse copyOf captures,traverse copyOf ps) of
            (Just captures',Just ps')->
              let p'=ps'!!i
                  params=take i ps'++fields++drop (i+1) ps'
                  inside=Inside (binderId p') (binderType p) pr fields (selfCall self (map binderId captures') (length ps)) key (map binderId captures') i
                    (map binderType params) (exprType body)
              in do
                rewritten<-state (runRewrite (rewriteBody fresh linears constructors forwards (Just inside) body0))
                case rewritten of
                  Just worked | binderId p' `notElem` localUses worked->do
                    wrapper<-wrap
                    case here of
                      Just callee->modify (\(Build n cs fs)->Build n cs ((callee,Forward key i (length ps) pr (map binderType params) (exprType body)):fs))
                      Nothing->pure ()
                    pure (Just (wrapper,CodeFunction key EntryCode captures' params worked))
                  _->put before >> pure Nothing
            _->put before >> pure Nothing
          where
            wrap=do
              binds<-zipWithM (\k ty->fresh (binderName p++".w"++show (k::Int)) ty) [0..] fieldTypes
              let fieldPatterns=[Pattern (binderType b) "" (Bind b) | b<-binds]
                  pattern=Pattern (binderType p) "" (case productShape pr of
                    TupleShape->TuplePattern fieldPatterns
                    ConstructorShape name->ConstructorPattern name fieldPatterns
                    RecordShape names->RecordPattern (zip names binds))
                  args=map ref (take i ps)++map ref binds++map ref (drop (i+1) ps)
                  call=gen (exprType body) (CodeCall key mine args)
                  -- The original body's own recursive calls reach the worker
                  -- where they build the product. It does not know the shape
                  -- of its parameter: no binder stands for it.
                  outside=Inside (BinderId (Namespace (space++"/none")) 0) (binderType p) pr [] (selfCall self mine (length ps)) key mine i
                    (map binderType (take i ps)++fieldTypes++map binderType (drop (i+1) ps)) (exprType body)
              rewrittenOrig<-state (runRewrite (rewriteBody fresh linears constructors forwards (Just outside) body))
              let original=maybe body id rewrittenOrig
              -- A shape the type always has: the wrapper is the call. Another
              -- constructor of the type runs the original body.
              pure fn {functionBody=gen (exprType body) (if always sole pr then LetPattern pattern (ref p) call
                else MatchTail CaseMatch [ref p] [Alternative [pattern] [] call] original)}

-- Calls from anywhere in the unit that build a wrapper's product in place
-- call its worker with the fields. True: something changed.
redirectClosed :: TypeContext -> M.Map Callee Forward -> CodeLibrary -> ClosedFunction -> Either String (ClosedFunction,Bool)
redirectClosed types@(TypeContext linears constructors) forwards library input
  | not (any reaches (bodies input))=pure (input,False)
  | otherwise=do
      let owner=functionName (closedRoot input)
          space="$fields_redirect/"++owner
          everyBinder=concat [functionParameters f++allBinders (functionBody f) | f<-closedRoot input:map codeAsFunction (M.elems (closedCode input))]
          start=1+maximum (0:[n | b<-everyBinder,BinderId (Namespace s) n<-[binderId b],s==space])
          fresh :: String -> Type -> State Int Binder
          fresh stem ty=do
            n<-get
            put (n+1)
            pure (Binder (BinderId (Namespace space) n) ("$fields_r_"++show n++"."++stem)
              (Forall [] [] ty) (linShapeT linears ty))
          go :: Expr -> State Int Expr
          go e=state (\s->case runRewrite (rewriteBody fresh linears constructors forwards Nothing e) s of
            (Just e',s')->(e',s')
            (Nothing,s')->(e,s'))
          (rootBody',codes')=evalState (do
            rb<-go (functionBody (closedRoot input))
            cs<-traverse (\c->(\b->c {codeBody=b}) <$> go (codeBody c)) (closedCode input)
            pure (rb,cs)) start
      output<-rewriteClosed types (\root _->Right (root {functionBody=rootBody'},codes'))
        (mergeClosedLibrary library input)
      pure (output,True)
  where
    reaches body=or [True | e<-nodes body,Just (callee,args)<-[calleeOf e],Just fw<-[M.lookup callee forwards],
      length args==forwardArity fw,any (\x->shaped linears constructors x==Just (forwardProduct fw)) (leaves (args!!forwardAt fw))]
