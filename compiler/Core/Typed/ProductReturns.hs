-- Product returns on typed Core.
--
--     divmod a b = (a / b, a % b)
--     (q, r) = divmod x y
--
-- builds a tuple only for the caller to take it apart. A function whose every
-- result is one product shape (a tuple, a record, one constructor with its
-- fields: two to eight of them), written in place or answered by a call of
-- another such function, gets a private twin `$worker.retN.NAME`: the same
-- body, its calls in result position going to the twins. The name is the
-- contract with lowering (Core.Opt.PairReturns.productWorkerWidth): the twin
-- answers its N fields in registers and builds nothing. A pattern binding
-- whose value is a call of such a function and whose pattern is that shape,
-- or a `case` over such a call whose arms all have that shape or `_`, calls
-- the twin. Lowering binds the fields from the registers
-- (Codegen.LowerTyped.lowerBind, Codegen.Lower.lowerProduct).
--
-- In typed Core the twin has the function's own type: the verifier checks
-- it as any closed code. Twins are made only where a call site reaches them.
-- A loop's twin is the loop, its calls of itself reaching the twin.
--
-- A join point (the shared rest of a match whose arms have guards: clause
-- functions, Core.Typed.Close) is an entry as well. A function whose result
-- comes through a join answers what the join answers. Its twin jumps to the
-- join's twin `$worker.retN.$typed_join...`, a join with the same captures
-- and parameters, whose results answer in registers in turn. A code entry
-- with captures (a walker into which callback specialization copied its
-- callback, `$typed.mono...`) is the same: its twin has its captures, and a
-- call hands the twin the captures it handed the entry.
--
-- Region placement has run (Compiler.Compile.Link, "checked regions"): the
-- call regions are in the code. A region's exit hands one value out, so a
-- call under a region stays a call of the function itself: a pattern binding
-- of it is not a site, and a twin whose result comes through a region exit
-- reads its fields from that value (Codegen.Lower.unpackProduct). The call
-- still says which product the value is.
module Core.Typed.ProductReturns
  (Answer(..),Leaf(..),answersClosed,admitted,sitesClosed,twinKey,twinsClosed,redirectReturnsClosed,mapLeaves) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Walk
import Core.Typed.FieldWorkers (Callee(..),Product(..),Shape(..),calleeOf,leaves,nodes,failing,unNote,closedRow,fits)
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Control.Monad.State.Strict
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- Where a result comes from.
data Leaf=Make Product | Call Callee | Trap deriving (Eq,Show)

-- An entry: its types (without its captures) and, when every result is a
-- product written in place, a call or a failure, those results.
data Answer=Answer {answerParameters :: [Type],answerResult :: Type,answerLeaves :: Maybe [Leaf]}

-- A call that names its callee: a function of the program, or a code entry
-- with the captures the caller hands it.
callOf :: Expr -> Maybe (Callee,[BinderId],[Expr])
callOf e=case exprNode e of
  CodeCall k cs args->Just (CodeCallee k,cs,args)
  _->(\(callee,args)->(callee,[],args)) <$> calleeOf e

label :: Callee -> String
label (DefinitionCallee n)=n
label (CodeCallee (CodeId n))=n

twinKey :: Int -> Callee -> CodeId
twinKey n callee=CodeId ("$worker.ret"++show n++"."++label callee)

-- A product written in place, whatever the order its fields are written in:
-- the twin keeps the expression, only its place changes.
made :: M.Map String Scheme -> Expr -> Maybe Product
made constructors e=case exprNode x of
  TupleValue xs->Just (Product TupleShape (length xs))
  RecordValue fs | Just row<-closedRow (exprType x),length row==length fs->Just (Product (RecordShape (map fst row)) (length fs))
  Construct n xs->Just (Product (ConstructorShape n) (length xs))
  Apply {} | Just (DefinitionCallee n,args)<-calleeOf x,Just k<-arity n,k==length args->Just (Product (ConstructorShape n) k)
  _->Nothing
  where
    x=unNote e
    arity name=case M.lookup name constructors of
      Just (Forall _ _ t)->Just (count t)
      Nothing->Nothing
    count (TFn _ t)=1+count t
    count _=0::Int

-- The entries of one closed function: the function itself, its code entries
-- and its join points. A code entry or a join reaches its captures by
-- position, and its twin has the same captures: a callback specialized into
-- a walker (Core.Typed.Callback) is a code entry that keeps values of its
-- caller.
data Entry=Entry {entryCallee :: Callee,entryJoin :: Bool,entryCaptures :: [Binder],entryParameters :: [Binder],entryBody :: Expr}

entries :: ClosedFunction -> [Entry]
entries input=Entry (DefinitionCallee (functionName root)) False [] (functionParameters root) (functionBody root)
  :[Entry (CodeCallee k) (codeKind c==JoinCode) (codeCaptures c) (codeParameters c) (codeBody c) | (k,c)<-M.toList (closedCode input),
    codeKind c==EntryCode || codeKind c==JoinCode]
  where root=closedRoot input

answersClosed :: TypeContext -> ClosedFunction -> [(Callee,Answer)]
answersClosed (TypeContext _ constructors) input=
  [(callee,Answer (map binderType ps) (exprType body) (if (null ps && not join) || not (all ordinary (nodes body)) then Nothing else mapM leaf (leaves body)))
  | Entry callee join _ ps body<-entries input]
  where
    leaf e
      | failing e=Just Trap
      | Just pr<-made constructors e=Just (Make pr)
      | JoinCall k _ _<-exprNode (unNote e)=Just (Call (CodeCallee k))
      | Just (callee,_,_)<-callOf (regional (unNote e))=Just (Call callee)
      | otherwise=Nothing
    regional x=case exprNode x of
      CallRegion y->unNote y
      _->x
    -- the list-builder protocol names its own results
    ordinary e=case exprNode e of
      ListBuilder {}->False
      SetField {}->False
      _->True

-- The entries that answer one product shape of `least` to `most` fields on
-- every path, written in place or answered by another such entry.
--
-- A function that reaches itself through its calls in result position is a
-- loop. Its twin is the loop again, its calls of itself going to the twin,
-- which lowering makes a jump. Region placement has run: a loop whose cycle
-- has a planned region (`planned`, the plan's loop members) is copied into
-- the region's helpers at emission, and the region's exit hands one value
-- out, so the product is built all the same. Such a loop is left out, with
-- what forwards to it.
admitted :: S.Set String -> Int -> Int -> M.Map Callee Answer -> M.Map Callee Product
admitted planned least most answers=prune (M.filterWithKey (\f _->not (regioned f)) (M.mapMaybe one (grow start)))
  where
    paths=M.mapMaybe answerLeaves answers
    calls f=[g | Call g<-M.findWithDefault [] f paths]
    reachable f=go S.empty (calls f)
      where go seen []=seen
            go seen (g:rest) | g `S.member` seen=go seen rest
                             | otherwise=go (S.insert g seen) (calls g++rest)
    -- a loop whose cycle holds a function of a planned loop region
    regioned f=f `S.member` there && any (\g->label g `S.member` planned) (f:[g | g<-S.toList there,f `S.member` reachable g])
      where there=reachable f
    start=M.map (\ls->S.fromList [pr | Make pr<-ls]) paths
    grow shapes=
      let next=M.mapWithKey (\f own->S.unions (own:[M.findWithDefault S.empty g shapes | g<-calls f])) shapes
      in if next==shapes then shapes else grow next
    one shapes=case S.toList shapes of
      [pr] | productWidth pr>=least,productWidth pr<=most->Just pr
      _->Nothing
    -- every call in result position answers the same product
    prune known=
      let keep=M.filterWithKey (\f pr->and [M.lookup g known==Just pr | g<-calls f]) known
      in if M.size keep==M.size known then known else prune keep

fitsPattern :: Pattern -> Product -> Bool
fitsPattern q pr=case (patNode q,productShape pr) of
  (TuplePattern qs,TupleShape)->length qs==productWidth pr
  (ConstructorPattern n qs,ConstructorShape m)->n==m && length qs==productWidth pr
  (RecordPattern _,RecordShape _)->True
  _->False

-- A pattern binding of a call of an admitted function, the pattern its shape;
-- or a `case` over such a call whose every arm's pattern is that shape or
-- `_`. Either way the value is only taken apart: no pattern binds it whole.
-- The call may come after bindings and statements of the bound expression
-- (an inlined wrapper leaves its entry tick there); they are returned
-- outermost first, to be moved in front of the binding or the `case`. A
-- code entry's call comes with the captures it hands over.
site :: M.Map Callee Product -> M.Map Callee Answer -> Expr -> Maybe (Callee,Product,[BinderId],[Expr],[Expr -> Expr])
site known answers e=case exprNode e of
  LetPattern q rhs _ | Just found@(_,pr,_,_,_)<-called rhs,fitsPattern q pr->Just found
  Let t rhs body | Just found@(_,pr,_,_,_)<-called rhs,readable pr (binderId t) body->Just found
  Match CaseMatch [rhs] alts@(_:_) | Just found@(_,pr,_,_,_)<-called rhs,all (shaped pr) alts->Just found
  _->Nothing
  where
    called rhs
      | (before,call)<-prefix rhs,Just (callee,cs,args)<-callOf call,Just pr<-M.lookup callee known,
        Just answer<-M.lookup callee answers,length args==length (answerParameters answer),
        fits False (answerParameters answer) (answerResult answer) (map exprType args) (exprType call)=Just (callee,pr,cs,args,before)
      | otherwise=Nothing
    prefix x=case exprNode x of
      Note y->prefix y
      Sequence a y->let (ws,call)=prefix y in (around (Sequence a):ws,call)
      Let b a y->let (ws,call)=prefix y in (around (Let b a):ws,call)
      _->([],x)
    around node body=Expr (exprType body) (exprShape body) Generated Nothing (node body)

-- An arm that takes the product apart, or does not look at it.
shaped :: Product -> Alternative -> Bool
shaped pr (Alternative [q] _ _)=case patNode q of
  Wildcard->True
  _->fitsPattern q pr
shaped _ _=False

-- A local read only as the scrutinee of cases whose arms take the product
-- apart (directly or through another name for it), or, for a record, by its
-- fields; and read at least once. Elaboration binds a case's scrutinee to
-- such a local: `case f x of (a, b) -> ...` is `let t = f x in case t of ...`.
readable :: Product -> BinderId -> Expr -> Bool
readable pr t body=any (mentions t) (nodes body) && ok (S.singleton t) body
  where
    ok xs e=case exprNode e of
      Var (Local u)->u `S.notMember` xs
      Let a rhs rest | named xs rhs->ok (S.insert (binderId a) xs) rest
      LetPattern q s rest | named xs s,fitsPattern q pr->ok xs rest
      Match CaseMatch [s] alts | named xs s->all (arm xs) alts
      MatchTail CaseMatch [s] alts k | named xs s->all (arm xs) alts && ok xs k
      RecordField s (_:_) | RecordShape _<-productShape pr,named xs s->True
      ClosureValue _ cs->not (any (`S.member` xs) cs)
      CodeCall _ cs args->not (any (`S.member` xs) cs) && all (ok xs) args
      JoinCall _ cs args->not (any (`S.member` xs) cs) && all (ok xs) args
      ReuseCell root x->root `S.notMember` xs && ok xs x
      _->all (ok xs) (kids e)
    arm xs alt@(Alternative _ gs body')=shaped pr alt && all (guarded xs) gs && ok xs body'
    guarded xs g=case g of
      BoolGuard x->ok xs x
      PatternGuard _ x->ok xs x
    named xs x=case exprNode (unNote x) of
      Var (Local u)->u `S.member` xs
      _->False
    mentions u x=case exprNode x of
      Var (Local v)->u==v
      _->False
    kids x=reverse (execState (mapChildrenM (\c->modify (c:) >> pure c) x) [])

bodies :: ClosedFunction -> [Expr]
bodies input=functionBody (closedRoot input):map codeBody (M.elems (closedCode input))

-- The functions whose twins the call sites of one closed function reach.
sitesClosed :: M.Map Callee Product -> M.Map Callee Answer -> ClosedFunction -> S.Set Callee
sitesClosed known answers input=S.fromList [callee | body<-bodies input,e<-nodes body,Just (callee,_,_,_,_)<-[site known answers e]]

-- Rewrite the values an expression may end in (Core.Typed.FieldWorkers.leaves).
mapLeaves :: (Expr -> Expr) -> Expr -> Expr
mapLeaves f e=case exprNode e of
  Let b a rest->e {exprNode=Let b a (mapLeaves f rest)}
  LetPattern q a rest->e {exprNode=LetPattern q a (mapLeaves f rest)}
  Sequence a b->e {exprNode=Sequence a (mapLeaves f b)}
  Note x->e {exprNode=Note (mapLeaves f x)}
  If c a b->e {exprNode=If c (mapLeaves f a) (mapLeaves f b)}
  MatchTail s xs alts fallback->e {exprNode=MatchTail s xs [Alternative qs gs (mapLeaves f arm) | Alternative qs gs arm<-alts] (mapLeaves f fallback)}
  Match s xs alts->e {exprNode=Match s xs [Alternative qs gs (mapLeaves f arm) | Alternative qs gs arm<-alts]}
  _->f e

-- A call in result position answers through the callee's twin, where that
-- twin is among `present`. A jump to a join goes to the join's twin, and a
-- call of a code entry to the entry's twin, with the same captures and
-- arguments.
forward :: TypeContext -> M.Map Callee Product -> M.Map Callee Answer -> (CodeId -> Bool) -> Expr -> Expr
forward (TypeContext linears _) known answers present e=case (exprNode x,callOf x) of
  (JoinCall k cs args,_) | Just pr<-M.lookup (CodeCallee k) known,present (twinKey (productWidth pr) (CodeCallee k))->
    x {exprNode=JoinCall (twinKey (productWidth pr) (CodeCallee k)) cs args}
  (_,Just (g,cs,args)) | Just pr<-M.lookup g known,Just answer<-M.lookup g answers,length args==length (answerParameters answer),
                  present (twinKey (productWidth pr) g),
                  fits False (answerParameters answer) (answerResult answer) (map exprType args) (exprType x)->
    Expr (exprType x) (linShapeT linears (exprType x)) Generated Nothing (CodeCall (twinKey (productWidth pr) g) cs args)
  _->e
  where x=unNote e

-- Add the twins of the entries of one closed function that are wanted. Their
-- calls in result position reach the twins of this closed function only; the
-- rest of the image's twins do not exist yet (redirectReturnsClosed). The
-- count is the twins.
twinsClosed :: Namespace -> TypeContext -> M.Map Callee Product -> M.Map Callee Answer -> S.Set Callee -> CodeLibrary -> ClosedFunction
  -> Either String (ClosedFunction,Int)
twinsClosed (Namespace ns) types known answers wanted library input
  | M.null twins=pure (input,0)
  | otherwise=do
      output<-rewriteClosed types (\root codes->Right (root,codes `M.union` twins)) (mergeClosedLibrary library input)
      pure (output,M.size twins)
  where
    owner=functionName (closedRoot input)
    space=Namespace (ns++"/returns/"++owner)
    chosen=[(en,pr) | en<-entries input,entryCallee en `S.member` wanted,
      Just pr<-[M.lookup (entryCallee en) known],twinKey (productWidth pr) (entryCallee en) `M.notMember` closedCode input]
    here=S.fromList [twinKey (productWidth pr) (entryCallee en) | (en,pr)<-chosen]<>M.keysSet (closedCode input)
    twins=M.fromList (evalState (mapM twin chosen) 0)
    twin :: (Entry,Product) -> State Int (CodeId,CodeFunction)
    twin (Entry callee join cs ps body,pr)=do
      let originals=cs++ps++allBinders body
      copies<-mapM (\b->do
        n<-get
        put (n+1)
        pure b {binderId=BinderId space n}) originals
      let renames=M.fromList (zip (map binderId originals) (map binderId copies))
          key=twinKey (productWidth pr) callee
          body'=mapLeaves (forward types known answers (`S.member` here)) (renameBinders renames body)
          (cs',rest)=splitAt (length cs) copies
      pure (key,CodeFunction key (if join then JoinCode else EntryCode) cs' (take (length ps) rest) body')

-- The call sites of one closed function call the twins, and its twins' calls
-- in result position reach the twins of the image (`library` holds them).
-- True: something changed.
redirectReturnsClosed :: TypeContext -> M.Map Callee Product -> M.Map Callee Answer -> CodeLibrary -> ClosedFunction -> Either String (ClosedFunction,Bool)
redirectReturnsClosed types known answers library input
  | S.null (sitesClosed known answers input) && not (any isTwin (M.keys (closedCode input)))=pure (input,False)
  | otherwise=do
      output<-rewriteClosed types (\root codes->Right (root {functionBody=go (functionBody root)},M.mapWithKey code codes)) merged
      pure (output,True)
  where
    merged=mergeClosedLibrary library input
    twinKeys=S.fromList [twinKey (productWidth pr) callee | (callee,pr)<-M.toList known]
    isTwin=(`S.member` twinKeys)
    present key=M.member key (closedCode input) || M.member key (closedImports merged)
    code key c
      | isTwin key=c {codeBody=mapLeaves (forward types known answers present) (go (codeBody c))}
      | otherwise=c {codeBody=go (codeBody c)}
    go e=let e'=runIdentityChildren e in case site known answers e' of
      Just (callee,pr,cs,args,before) | present (twinKey (productWidth pr) callee)->
        let call rhs=Expr (exprType rhs) (exprShape rhs) Generated Nothing (CodeCall (twinKey (productWidth pr) callee) cs args)
        in case exprNode e' of
          LetPattern q rhs rest->foldr ($) (e' {exprNode=LetPattern q (call rhs) rest}) before
          Let t rhs rest->foldr ($) (e' {exprNode=Let t (call rhs) rest}) before
          Match style [rhs] alts->foldr ($) (e' {exprNode=Match style [call rhs] alts}) before
          _->e'
      _->e'
    runIdentityChildren e=evalState (mapChildrenM (pure . go) e) ()
