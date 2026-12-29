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
-- contract with lowering (Core.Typed.ProductReturns.productWorkerWidth): the twin
-- answers its N fields in registers and builds nothing. A pattern binding
-- whose value is a call of such a function and whose pattern is that shape,
-- or a `case` over such a call whose arms all have that shape or `_`, calls
-- the twin. Lowering binds the fields from the registers
-- (Codegen.Expression.bindExpression, Codegen.Expression.lowerProduct).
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
-- reads its fields from that value (Codegen.Expression.unpackProduct). The call
-- still says which product the value is.
--
-- A product of one field (a constructor of one field, a record of one) has a
-- twin `$worker.ret1.NAME` too, which answers the field as any function
-- answers a value: the twin's type is the field's, not the function's, and
-- lowering knows no such name. Its results give their fields (a field still
-- evaluates where it did), its calls in result position go to the twins,
-- and any other result is taken apart where it is. At a site the field is
-- what the pattern's field pattern binds, what the arms of a `case` match
-- (an arm of another constructor of the type never runs and goes), and what
-- the local holds, its reads reading it.
module Core.Typed.ProductReturns
  (Answer(..),Leaf(..),answersClosed,admitted,sitesClosed,productWorkerWidth,twinKey,twinsClosed,redirectReturnsClosed,mapLeaves) where
import Core.Typed.Syntax
import Core.Typed.ReturnGraph (returnGroups)
import Core.Typed.Close
import Core.Typed.Walk
import Core.Typed.FieldWorkers (Callee(..),calleeLabel,Product(..),Shape(..),calleeOf,leaves,nodes,failing,closedRow,fits,fieldsAt)
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Ownership.Shape (LShape,isLin)
import Control.Monad.State.Strict
import Data.List (foldl',stripPrefix)
import Text.Read (readMaybe)
import Data.Maybe (isJust,mapMaybe)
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

productWorkerWidth :: String -> Maybe Int
productWorkerWidth name = do
  rest <- stripPrefix "$worker.ret" name
  let (digits, suffix) = break (== '.') rest
  n <- readMaybe digits
  -- ret1 deliberately uses the ordinary value convention, not TProduct 1.
  if n >= 2 && n <= 8 && not (null suffix) && digits == show n then Just n else Nothing

twinKey :: Int -> Callee -> CodeId
twinKey n callee=CodeId ("$worker.ret"++show n++"."++calleeLabel callee)

-- The type of a one-field product's field, at the product's type.
field :: TypeContext -> Product -> Type -> Maybe (Type,LShape)
field (TypeContext linears constructors) pr t=case fieldsAt constructors pr t of
  Just [f]->Just (f,linShapeT linears f)
  _->Nothing

-- A product written in place, whatever the order its fields are written in:
-- the twin keeps the expression, only its place changes.
made :: M.Map String Scheme -> Expr -> Maybe Product
made constructors e=case exprNode x of
  TupleValue xs->Just (Product TupleShape (length xs))
  RecordValue fs | Just row<-closedRow (exprType x),length row==length fs->Just (Product (RecordShape (map fst row)) (length fs))
  Construct n xs->Just (Product (ConstructorShape n) (length xs))
  -- a list literal of one element or more is its first cell (the twin writes
  -- it as one: consCell)
  ListValue (_:_)->Just (Product (ConstructorShape "Cons") 2)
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

-- Intent: a closed record parameter can answer its fields unchanged.
-- Expose projections only to analysis and the private twin. Never copy
-- a linear value or rebuild a record at the original public entry.
parameterLeaf :: TypeContext -> [Binder] -> Expr -> Expr
parameterLeaf (TypeContext linears _) ps e
  | Var (Local u)<-exprNode e, any ((==u) . binderId) ps
  , not (isLin (exprShape e)),Just row<-closedRow (exprType e),length row>=2 =
      e {exprNode=RecordValue [(n,Expr t (linShapeT linears t) Generated Nothing (RecordField e [n])) | (n,t)<-row]}
  | otherwise=e

answersClosed :: TypeContext -> ClosedFunction -> [(Callee,Answer)]
answersClosed types@(TypeContext _ constructors) input=
  [(callee,Answer (map binderType ps) (exprType body) (if (null ps && not join) || not (all ordinary (nodes body)) then Nothing else mapM (leaf (exprType body) . parameterLeaf types ps) (leaves body)))
  | Entry callee join _ ps body<-entries input]
  where
    leaf result e
      | failing e=Just Trap
      -- a one-field product's twin answers the field: its type must be known
      | Just pr<-made constructors e=if productWidth pr/=1 || isJust (field types pr result) then Just (Make pr) else Nothing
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
admitted planned least most answers = foldl' admit M.empty groups
  where
    paths = M.mapMaybe answerLeaves answers
    calls = M.map (\ls -> [g | Call g <- ls]) paths
    groups = returnGroups planned calls
    admit known names =
      let members = S.fromList names
          leavesHere = concat [paths M.! f | f <- names]
          built = [pr | Make pr <- leavesHere]
          forwarded = [g | Call g <- leavesHere, S.notMember g members]
      in case traverse (`M.lookup` known) forwarded of
        Just others | [pr] <- S.toList (S.fromList (built ++ others)),
                      productWidth pr >= least, productWidth pr <= most ->
          foldl' (\m n -> M.insert n pr m) known names
        _ -> known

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
  RecordField rhs (f:_) | Just found@(_,pr,_,_,_)<-called rhs,RecordShape [name]<-productShape pr,name==f->Just found
  Match CaseMatch [rhs] alts@(_:_) | Just found@(_,pr,_,_,_)<-called rhs,all (shaped pr) alts,live pr alts->Just found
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

-- An arm that takes the product apart, or does not look at it. A one-field
-- constructor's site takes an arm of another constructor of the type as
-- well: it never runs, and the site leaves it out.
shaped :: Product -> Alternative -> Bool
shaped pr (Alternative [q] _ _)=case patNode q of
  Wildcard->True
  _->fitsPattern q pr || other pr q
shaped _ _=False

-- A pattern of another constructor of the product's type: `Nil` in a case
-- over a call that answers a list literal.
other :: Product -> Pattern -> Bool
other pr q=case (patNode q,productShape pr) of
  (ConstructorPattern m _,ConstructorShape n)->m/=n
  _->False

-- A site of a product of two fields or more keeps its arms but those of
-- other constructors, which never run: at the `case` over the call, and at
-- the cases over a local that holds it (or another name for it).
dropOthers :: Product -> Expr -> Expr
dropOthers pr e=case exprNode e of
  Match s xs alts->e {exprNode=Match s xs (keep alts)}
  _->e
  where keep alts=[alt | alt@(Alternative qs _ _)<-alts,not (any (other pr) qs)]

dropOtherReads :: Product -> BinderId -> Expr -> Expr
dropOtherReads pr x=go (S.singleton x)
  where
    go xs e=case exprNode e of
      Let a rhs rest | named xs rhs->e {exprNode=Let a rhs (go (S.insert (binderId a) xs) rest)}
      Match CaseMatch [rhs] alts | named xs rhs->e {exprNode=Match CaseMatch [rhs] (map (arm xs) (keep alts))}
      MatchTail CaseMatch [rhs] alts k | named xs rhs->e {exprNode=MatchTail CaseMatch [rhs] (map (arm xs) (keep alts)) (go xs k)}
      _->evalState (mapChildrenM (pure . go xs) e) ()
    keep alts=[alt | alt@(Alternative qs _ _)<-alts,not (any (other pr) qs)]
    arm xs (Alternative qs gs body)=Alternative qs (map (guard xs) gs) (go xs body)
    guard xs g=case g of
      BoolGuard y->BoolGuard (go xs y)
      PatternGuard q y->PatternGuard q (go xs y)
    named xs rhs=case exprNode (unNote rhs) of
      Var (Local u)->u `S.member` xs
      _->False

-- The twin writes a list literal it answers as its first cell.
consCell :: Expr -> Expr
consCell e=case exprNode x of
  ListValue (y:ys)->x {exprNode=Construct "Cons" [y,x {exprOrigin=Generated,exprOffset=Nothing,exprNode=ListValue ys}]}
  _->e
  where x=unNote e

-- Some arm is left once the arms that never run go.
live :: Product -> [Alternative] -> Bool
live pr alts=or [not (other pr q) | Alternative [q] _ _<-alts]

-- A local read only as the scrutinee of cases whose arms take the product
-- apart (directly or through another name for it), as one parameter of an
-- inlined clause function's match whose clauses take it apart there, or, for
-- a record, by its fields; and read at least once. Elaboration binds a case's scrutinee to
-- such a local: `case f x of (a, b) -> ...` is `let t = f x in case t of ...`.
readable :: Product -> BinderId -> Expr -> Bool
readable pr t body=any (mentions t) (nodes body) && ok (S.singleton t) body
  where
    ok xs e=case exprNode e of
      Var (Local u)->u `S.notMember` xs
      Let a rhs rest | named xs rhs->ok (S.insert (binderId a) xs) rest
      LetPattern q s rest | named xs s,fitsPattern q pr->ok xs rest
      Match CaseMatch [s] alts | named xs s->all (arm xs) alts && live pr alts
      MatchTail CaseMatch [s] alts k | named xs s->all (arm xs) alts && live pr alts && ok xs k
      -- an inlined clause function matches all its parameters at once
      -- (`also (m, cs) more = ...`): one of them is the product
      Match (FunctionMatch _) ss alts | productWidth pr>=2,Just i<-position xs ss->all (ok xs) (dropAt i ss) && all (clause xs i) alts
      MatchTail (FunctionMatch _) ss alts k | productWidth pr>=2,Just i<-position xs ss->all (ok xs) (dropAt i ss) && all (clause xs i) alts && ok xs k
      RecordField s (_:_) | RecordShape _<-productShape pr,named xs s->True
      ClosureValue _ cs->not (any (`S.member` xs) cs)
      CodeCall _ cs args->not (any (`S.member` xs) cs) && all (ok xs) args
      JoinCall _ cs args->not (any (`S.member` xs) cs) && all (ok xs) args
      ReuseCell root x->root `S.notMember` xs && ok xs x
      _->all (ok xs) (kids e)
    arm xs alt@(Alternative _ gs body')=shaped pr alt && all (guarded xs) gs && ok xs body'
    position xs ss=case [i | (i,s)<-zip [0::Int ..] ss,named xs s] of
      [i]->Just i
      _->Nothing
    dropAt i ss=[s | (j,s)<-zip [0..] ss,j/=i]
    clause xs i (Alternative qs gs body')=case drop i qs of
      q:_->shaped pr (Alternative [q] [] body') && not (other pr q) && all (guarded xs) gs && ok xs body'
      []->False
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
      Just pr<-[M.lookup (entryCallee en) known],productWidth pr/=1 || isJust (field types pr (exprType (entryBody en))),
      twinKey (productWidth pr) (entryCallee en) `M.notMember` closedCode input]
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
          renamed=renameBinders renames (mapLeaves (parameterLeaf types ps) body)
          (cs',rest)=splitAt (length cs) copies
      body'<-if productWidth pr==1 then unwrapResults space types known answers (`S.member` here) pr renamed
        else pure (mapLeaves (consCell . forward types known answers (`S.member` here)) renamed)
      pure (key,CodeFunction key (if join then JoinCode else EntryCode) cs' (take (length ps) rest) body')

-- The body of a one-field product's twin: each result answers the field,
-- the twin's type being the field's. A product written in place gives its
-- field, which still evaluates where it did; a jump to a join or a call in
-- result position goes to that entry's twin; a failure stays one. Any other
-- result (a call under a region, or a call whose twin another function
-- holds) is taken apart where it is, by a pattern binding: a site, once
-- that twin is there (redirectReturnsClosed).
unwrapResults :: Namespace -> TypeContext -> M.Map Callee Product -> M.Map Callee Answer -> (CodeId -> Bool) -> Product -> Expr -> State Int Expr
unwrapResults space types@(TypeContext _ constructors) known answers present pr body=case field types pr (exprType body) of
  Just (t,s)->results t s body
  Nothing->pure body
  where
    results,result,project :: Type -> LShape -> Expr -> State Int Expr
    results t s e=let e'=e {exprType=t,exprShape=s} in case exprNode e of
      Let b a rest->(\r->e' {exprNode=Let b a r}) <$> results t s rest
      LetPattern q a rest->(\r->e' {exprNode=LetPattern q a r}) <$> results t s rest
      Sequence a b->(\r->e' {exprNode=Sequence a r}) <$> results t s b
      Note x->(\r->e' {exprNode=Note r}) <$> results t s x
      If c a b->(\a' b'->e' {exprNode=If c a' b'}) <$> results t s a <*> results t s b
      MatchTail st xs alts fallback->(\alts' f->e' {exprNode=MatchTail st xs alts' f}) <$> mapM (arm t s) alts <*> results t s fallback
      Match st xs alts->(\alts'->e' {exprNode=Match st xs alts'}) <$> mapM (arm t s) alts
      _->result t s e
    arm :: Type -> LShape -> Alternative -> State Int Alternative
    arm t s (Alternative qs gs x)=Alternative qs gs <$> results t s x
    result t s e
      | Just _<-made constructors x=pure (fieldOf x)
      | failing e=pure (Expr t s (exprOrigin x) (exprOffset x) (exprNode x))
      | JoinCall k cs args<-exprNode x,M.member (CodeCallee k) known,present (twinKey 1 (CodeCallee k))=
          pure (Expr t s Generated Nothing (JoinCall (twinKey 1 (CodeCallee k)) cs args))
      | Just (g,cs,args)<-callOf x,Just pr'<-M.lookup g known,productWidth pr'==1,Just answer<-M.lookup g answers,
        length args==length (answerParameters answer),present (twinKey 1 g),
        fits False (answerParameters answer) (answerResult answer) (map exprType args) (exprType x)=
          pure (Expr t s Generated Nothing (CodeCall (twinKey 1 g) cs args))
      | otherwise=project t s e
      where x=unNote e
    fieldOf x=case exprNode x of
      Construct _ [f]->f
      RecordValue [(_,f)]->f
      _ | Just (_,[f])<-calleeOf x->f
      _->x
    project t s e=case productShape pr of
      RecordShape [f]->pure (Expr t s Generated Nothing (RecordField e [f]))
      ConstructorShape k->do
        n<-get
        put (n+1)
        let b=Binder (BinderId space n) "field" (Forall [] [] t) s
            q=Pattern (exprType e) k (ConstructorPattern k [Pattern t "field" (Bind b)])
        pure (Expr t s Generated Nothing (LetPattern q e (Expr t s Generated Nothing (Var (Local (binderId b))))))
      TupleShape->pure e

-- A site of a one-field product's function calls the twin, which answers
-- the field: a pattern binding binds it with the field's pattern; a `case`
-- matches it, the arms of other constructors going; a local holds it, and
-- its reads read it (unwrapReads).
unwrapSite :: TypeContext -> Product -> CodeId -> [BinderId] -> [Expr] -> Expr -> Maybe Expr
unwrapSite types pr key cs args e=case exprNode e of
  LetPattern q rhs rest->do
    (t,s)<-field types pr (exprType rhs)
    inner<-fieldPattern t q
    pure (e {exprNode=bindField inner (call t s) rest})
  Let b rhs rest->do
    (t,s)<-field types pr (exprType rhs)
    pure (e {exprNode=Let (retype t s b) (call t s) (unwrapReads pr t s (binderId b) rest)})
  RecordField rhs (_:path)->do
    (t,s)<-field types pr (exprType rhs)
    pure (if null path then call t s else e {exprNode=RecordField (call t s) path})
  Match style [rhs] alts->do
    (t,s)<-field types pr (exprType rhs)
    pure (e {exprNode=Match style [call t s] (mapMaybe (unwrapArm pr t) alts)})
  _->Nothing
  where call t s=Expr t s Generated Nothing (CodeCall key cs args)

-- The local holds the field now. A `case` over it (or over another name
-- for it) matches the field, a pattern binding of it binds the field, and a
-- record's field read is the field. `readable` admitted no other read.
unwrapReads :: Product -> Type -> LShape -> BinderId -> Expr -> Expr
unwrapReads pr t s x=go (S.singleton x)
  where
    go xs e=case exprNode e of
      Let a rhs rest | Just v<-named xs rhs->e {exprNode=Let (retype t s a) (ref v) (go (S.insert (binderId a) xs) rest)}
      LetPattern q rhs rest | Just v<-named xs rhs,Just inner<-fieldPattern t q->e {exprNode=bindField inner (ref v) (go xs rest)}
      Match CaseMatch [rhs] alts | Just v<-named xs rhs->e {exprNode=Match CaseMatch [ref v] (arms xs alts)}
      MatchTail CaseMatch [rhs] alts k | Just v<-named xs rhs->e {exprNode=MatchTail CaseMatch [ref v] (arms xs alts) (go xs k)}
      RecordField rhs (_:path) | Just v<-named xs rhs->if null path then e {exprNode=exprNode v} else e {exprNode=RecordField (ref v) path}
      _->evalState (mapChildrenM (pure . go xs) e) ()
    named xs rhs=case exprNode (unNote rhs) of
      Var (Local u) | u `S.member` xs->Just (unNote rhs)
      _->Nothing
    ref v=v {exprType=t,exprShape=s}
    arms xs alts=[Alternative qs (map (guard xs) gs) (go xs body) | Just (Alternative qs gs body)<-map (unwrapArm pr t) alts]
    guard xs g=case g of
      BoolGuard y->BoolGuard (go xs y)
      PatternGuard q y->PatternGuard q (go xs y)

-- An arm over the field: the product's pattern gives its field's pattern, a
-- `_` matches the field, and an arm of another constructor goes.
unwrapArm :: Product -> Type -> Alternative -> Maybe Alternative
unwrapArm pr t (Alternative [q] gs body)
  | Wildcard<-patNode q=Just (Alternative [q {patType=t}] gs body)
  | other pr q=Nothing
  | Just inner<-fieldPattern t q=Just (Alternative [inner] gs body)
unwrapArm _ _ alt=Just alt

-- The pattern of a one-field product's field.
fieldPattern :: Type -> Pattern -> Maybe Pattern
fieldPattern t q=case patNode q of
  ConstructorPattern _ [inner]->Just inner
  RecordPattern [(_,b)]->Just (Pattern t (binderName b) (Bind b))
  _->Nothing

bindField :: Pattern -> Expr -> Expr -> Node
bindField q value rest=case patNode q of
  Bind b->Let b value rest
  _->LetPattern q value rest

retype :: Type -> LShape -> Binder -> Binder
retype t s b=b {binderScheme=Forall [] [] t,binderShape=s}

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
    widths=M.fromList [(twinKey (productWidth pr) callee,productWidth pr) | (callee,pr)<-M.toList known]
    isTwin=(`M.member` widths)
    present key=M.member key (closedCode input) || M.member key (closedImports merged)
    -- a one-field twin's results are fields, not calls to forward
    code key c
      | M.findWithDefault 0 key widths>=2=c {codeBody=mapLeaves (consCell . forward types known answers present) (go (codeBody c))}
      | otherwise=c {codeBody=go (codeBody c)}
    go e=let e'=runIdentityChildren e in case site known answers e' of
      Just (callee,pr,cs,args,before) | productWidth pr==1,present (twinKey 1 callee),
                                        Just e''<-unwrapSite types pr (twinKey 1 callee) cs args e'->foldr ($) e'' before
      Just (callee,pr,cs,args,before) | productWidth pr>=2,present (twinKey (productWidth pr) callee)->
        let call rhs=Expr (exprType rhs) (exprShape rhs) Generated Nothing (CodeCall (twinKey (productWidth pr) callee) cs args)
        in case exprNode e' of
          LetPattern q rhs rest->foldr ($) (e' {exprNode=LetPattern q (call rhs) rest}) before
          Let t rhs rest->foldr ($) (e' {exprNode=Let t (call rhs) (dropOtherReads pr (binderId t) rest)}) before
          Match style [rhs] alts->foldr ($) (dropOthers pr (e' {exprNode=Match style [call rhs] alts})) before
          _->e'
      _->e'
    runIdentityChildren e=evalState (mapChildrenM (pure . go) e) ()
