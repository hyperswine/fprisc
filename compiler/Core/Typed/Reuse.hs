-- Constructor reuse on typed Core.
--
--     s1 = { s | amount = s.amount + n }
--     if s1.amount > 100 then { s1 | amount = 100 } else s1
--
-- builds a record only to copy it into a second one. A local bound to a
-- product written in place holds a cell nothing else refers to. Where every
-- later use of the local reads its fields, and one more product of the same
-- layout is then built from them, that product is written over the cell
-- (`ReuseCell`) instead of into a new one.
--
-- The proof is the erased pass's (Reuse.hs), on checked code:
--
--   * the root is a `let` whose value is, on every path, one product shape
--     written in place (or a failure);
--   * between the binding and the store the root is only read: a field, a
--     pattern that takes it apart, an update of it. It is never passed,
--     captured, stored or returned inside another value. A local bound to
--     the root itself is the root under another name;
--   * nothing evaluated in between can reset the pool the cell is in: a
--     call region, a call of a function that reaches a reset (`resetting`:
--     Reuse.Analysis.poolResetters, with the planned loops' functions), or a
--     call through a value;
--   * a path that hands the root's cell on (the reused product, or the root
--     itself) to a `let` makes that local the next root.
--
-- Fields are evaluated before the store (Codegen.Expression), so a field may read
-- the cell it is written into.
--
-- Consuming workers: a definition that, on every path, returns its
-- parameter's cell or a product built over it gets a private entry
-- (`$worker.consume.N.f`) that owns that parameter. A caller whose root is
-- that argument, and not used after the call, hands the cell to the worker
-- (Plan, planClosed, workerClosed; Core.Typed.Pipeline.reusePrograms makes
-- the workers some call in the image reaches).
--
-- Not here yet, and still found by the erased pass that runs after erasure:
-- list spines, elements and owned maps (Reuse.ListSpine).
module Core.Typed.Reuse (reuseClosed,Plan(..),planClosed,handedClosed,workerClosed,consuming,cheapTree,cheapBranches) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Walk
import Core.Typed.FieldWorkers (Product(..),Shape(..),Callee(..),calleeOf,closedRow,failing,unNote)
import Core.Identity (BinderId(..),Namespace(..))
import Type.Syntax (Scheme(..),Type(..))
import Core.Typed.Contract (checkInstance)
import Control.Monad.State.Strict
import Compiler.VectorLayout (builderRuntimeName)
import Data.Functor.Const (Const(..))
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- The definition with its reuse written in, and how many products are built
-- over a cell. Twins that answer their fields in registers build nothing at
-- their results, and the list builders' cells follow their own protocol:
-- both are left as they are.
-- `scalarized`: the widths whose cheap local products the last link stage
-- keeps in registers (Core.Typed.LocalProducts.localPacksClosed); such a
-- local needs no cell, so it is not made a root, unless it is updated.
-- `plans`: the consuming workers a call may hand its root to; the input
-- imports their contracts.
reuseClosed :: Namespace -> TypeContext -> (Int -> Bool) -> S.Set String -> M.Map String Plan -> ClosedFunction -> Either String (ClosedFunction,Int)
reuseClosed space types scalarized resetting plans input=do
  let (root,codes,changed)=rewritten space scalarized resetting plans input
  if not changed then pure (input,0) else do
    result<-rewriteClosed types (\_ _->Right (root,codes)) input
    pure (result,total result-total input)
  where
    total f=sum (map marks (functionBody (closedRoot f):map codeBody (M.elems (closedCode f))))

-- The definitions whose consuming workers the closed function's calls
-- would reach, before the workers are made (nothing is checked).
handedClosed :: Namespace -> (Int -> Bool) -> S.Set String -> M.Map String Plan -> ClosedFunction -> S.Set String
handedClosed space scalarized resetting plans input=
  let (root,codes,_)=rewritten space scalarized resetting plans input
      keys=S.fromList [k | body<-functionBody root:map codeBody (M.elems codes),x<-nodes body,CodeCall k _ _<-[exprNode x],consuming k]
  in S.fromList [name | (name,plan)<-M.toList plans,S.member (planKey plan) keys]

rewritten :: Namespace -> (Int -> Bool) -> S.Set String -> M.Map String Plan -> ClosedFunction -> (Function,M.Map CodeId CodeFunction,Bool)
rewritten (Namespace ns) scalarized resetting plans input=(fst root,M.map fst codes,snd root || any snd (M.elems codes))
  where
    (root,next)=function start (closedRoot input)
    (codes,_)=runState (traverse (\c->state (code c)) (closedCode input)) next
    owner=functionName (closedRoot input)
    space=ns++"/reuse/"++owner
    everyBinder=concat [functionParameters f++allBinders (functionBody f) | f<-closedRoot input:map codeAsFunction (M.elems (closedCode input))]
    start=1+maximum (0:[n | b<-everyBinder,BinderId (Namespace s) n<-[binderId b],s==space])
    function n f=let (body,n')=one n (functionName f) (functionBody f) in ((f {functionBody=body},marks body>marks (functionBody f)),n')
    code c n=let CodeId name=codeId c
                 (body,n')=one n name (codeBody c)
             in ((c {codeBody=body},marks body>marks (codeBody c)),n')
    -- a consuming worker's body was proved when it was made
    one n name body
      | "$worker.ret" `isPrefixOf` name || "$worker.consume." `isPrefixOf` name || builder body=(body,n)
      | otherwise=runState (rewrite (Namespace space) owner scalarized (Env resetting plans) body) n

-- What the proof reads: the functions that may reset the pool, and the
-- consuming workers there are.
data Env=Env {envResetting :: S.Set String,envPlans :: M.Map String Plan}

-- A consuming worker: a private entry of the definition, its parameter at
-- `planSlot` owned. Every path returns that parameter's cell, or a product
-- of `planShape` built over it, so a caller that hands it a cell gets the
-- same cell back. Other parameters stay borrowed.
-- `planContract`: the worker's, once it is made; a call is handed to it
-- only as an instance of it, as Core.Typed.Verify checks the call.
data Plan=Plan {planSlot :: Int,planShape :: Product,planArity :: Int,planKey :: CodeId,planContract :: Maybe CodeContract}

consumeKey :: Int -> String -> CodeId
consumeKey i name=CodeId ("$worker.consume."++show i++"."++name)

-- The first parameter of a definition whose cell its result can be built
-- over, as the erased pass chooses it (Reuse.reuseProgramWithImports).
planClosed :: S.Set String -> ClosedFunction -> Maybe (String,Plan)
planClosed resetting input
  | "$worker." `isPrefixOf` name || null ps || length ps>64 || not (bounded 256 body) || builder body=Nothing
  | otherwise=case [plan | (i,p)<-zip [0..] ps,Just plan<-[candidate i p]] of
      plan:_->Just (name,plan)
      []->Nothing
  where
    root=closedRoot input
    name=functionName root
    ps=functionParameters root
    body=functionBody root
    candidate i p=do
      shape<-maybe (recursiveShape name i body) Just (freshShape body)
      let plan=Plan i shape (length ps) (consumeKey i name) Nothing
      _<-consumingBody resetting name plan (binderId p) body
      pure plan

-- The one product shape the definition's calls of itself pass at the slot.
recursiveShape :: String -> Int -> Expr -> Maybe Product
recursiveShape name slot e=case S.toList shapes of
  [p] | productWidth p>0,productWidth p<=64->Just p
  _->Nothing
  where shapes=S.fromList [p | x<-nodes e,Just (DefinitionCallee f,args)<-[calleeOf x],f==name,a:_<-[drop slot args],Just p<-[productOf a]]

-- The worker's body: the parameter is the root. A call of the definition
-- itself whose argument at the slot is a product of the shape built from
-- the root calls the worker with that product built over the cell.
consumingBody :: S.Set String -> String -> Plan -> BinderId -> Expr -> Maybe Expr
consumingBody resetting name plan root=go
  where
    roots=S.singleton root
    safe=quiet resetting roots
    i=planSlot plan
    go e=case exprNode e of
      Note x->(\x'->e {exprNode=Note x'}) <$> go x
      If c a b | safe c->(\a' b'->e {exprNode=If c a' b'}) <$> go a <*> go b
      _ | Just (DefinitionCallee f,args)<-calleeOf e,f==name,length args==planArity plan,all safe args,
          not (any (mentions roots) (drop (i+1) args)),Just arg<-cell (args!!i)->
          Just (e {exprNode=CodeCall (planKey plan) [] (take i args++[arg]++drop (i+1) args)})
      _->consume (Env resetting M.empty) root roots (planShape plan) e
    -- only a product written in place, or an update of the root, is built
    -- over a cell (Core.Typed.Verify)
    cell a=case exprNode (unNote a) of
      Construct {} | fits->over
      TupleValue {} | fits->over
      RecordValue {} | fits->over
      RecordUpdate b _ | fits,isRoot roots b->over
      PlannedUpdate b _ | fits,isRoot roots b->over
      _->Nothing
      where fits=productOf a==Just (planShape plan)
            over=Just (a {exprNode=ReuseCell root a})

-- The workers of the definition among `plans`, made as its private
-- entries: a copy of the body under fresh binders, proved again. The
-- count is the workers.
workerClosed :: Namespace -> TypeContext -> S.Set String -> M.Map String Plan -> ClosedFunction -> Either String (ClosedFunction,Int)
workerClosed (Namespace ns) types resetting plans input=case M.lookup name plans of
  Just plan | M.notMember (planKey plan) (closedCode input)->do
    let originals=ps++allBinders (functionBody root)
        copies=[b {binderId=BinderId (Namespace space) n} | (b,n)<-zip originals [0..]]
        renames=M.fromList (zip (map binderId originals) (map binderId copies))
        params=take (length ps) copies
        body=renameBinders renames (functionBody root)
    out<-maybe (Left ("typed reuse: the worker of "++name++" no longer proves")) Right
      (consumingBody resetting name plan (binderId (params!!planSlot plan)) body)
    output<-rewriteClosed types (\r codes->Right (r,M.insert (planKey plan) (CodeFunction (planKey plan) EntryCode [] params out) codes)) input
    pure (output,1)
  _->pure (input,0)
  where
    root=closedRoot input
    name=functionName root
    ps=functionParameters root
    space=ns++"/consume/"++name

sites :: Expr -> Int
sites e=length [() | x<-nodes e,ReuseCell {}<-[exprNode x]]

-- Cells built over, and cells handed to a consuming worker.
marks :: Expr -> Int
marks e=length [() | x<-nodes e,case exprNode x of
  ReuseCell {}->True
  CodeCall k _ _->consuming k
  _->False]

consuming :: CodeId -> Bool
consuming (CodeId k)="$worker.consume." `isPrefixOf` k

builder :: Expr -> Bool
builder e=or [True | x<-nodes e,case exprNode x of ListBuilder {}->True;SetField {}->True;_->False]

kids :: Expr -> [Expr]
kids e=getConst (mapChildrenM (\c->Const [c]) e)

nodes :: Expr -> [Expr]
nodes e=e:concatMap nodes (kids e)

bounded :: Int -> Expr -> Bool
bounded n e=length (take (n+1) (nodes e))<=n

rewrite :: Namespace -> String -> (Int -> Bool) -> Env -> Expr -> State Int Expr
rewrite space owner scalarized env=go
  where
    go :: Expr -> State Int Expr
    go e=case exprNode e of
      -- a uniqueness proof never moves into a closure
      Lambda {}->pure e
      Let x a b->do
        a'<-go a
        b'<-go b
        pure e {exprNode=Let x a' (maybe b' (\shape->tryRoot env (binderId x) shape b') (rootIn (binderId x) a' b'))}
      -- a product taken apart where it is built has no name: it is given
      -- one when the cell is then built over
      LetPattern p a b | not (whole p)->do
        a'<-go a
        b'<-go b
        named a' (\x->e {exprNode=LetPattern p x b'}) (e {exprNode=LetPattern p a' b'})
      Match CaseMatch [a] alts | local a==Nothing->do
        a'<-go a
        alts'<-traverse (\(Alternative ps gs body)->Alternative ps <$> traverse guard gs <*> go body) alts
        named a' (\x->e {exprNode=Match CaseMatch [x] alts'}) (e {exprNode=Match CaseMatch [a'] alts'})
      _->mapChildrenM go e
    root a=case freshShape a of
      Just shape | not (scalarized (productWidth shape) && cheapTree a)->Just shape
      _->Nothing
    -- the erased optimizer takes apart only a local whose every use reads
    -- a field: one updated, passed or returned keeps its cell
    rootIn x a b=case freshShape a of
      Just shape | not (projected (S.singleton x) b)->Just shape
      _->root a
    guard (BoolGuard x)=BoolGuard <$> go x
    guard (PatternGuard p x)=PatternGuard p <$> go x
    whole p=case patNode p of Bind _->True;_->False
    -- `use` reads the value through a local; kept only where that local's
    -- cell is built over
    named :: Expr -> (Expr -> Expr) -> Expr -> State Int Expr
    named a use plain=case root a of
      Nothing->pure plain
      Just shape->do
        n<-get
        let uid=BinderId space n
            x=Binder uid ("$reuse_"++show n++"."++owner) (Forall [] [] (exprType a)) (exprShape a)
            body=use (a {exprOrigin=Generated,exprOffset=Nothing,exprNode=Var (Local uid)})
            tried=tryRoot env uid shape body
        if marks tried>marks body then put (n+1) >> pure (plain {exprNode=Let x a tried}) else pure plain

tryRoot :: Env -> BinderId -> Product -> Expr -> Expr
tryRoot env x shape b
  | bounded 256 b=fromMaybe b (useRoot env x (S.singleton x) shape b)
  | otherwise=b

-- Is every use of the local, or of a name bound to it, a field read or a
-- pattern that takes it apart?
projected :: S.Set BinderId -> Expr -> Bool
projected xs e=case exprNode e of
  Var (Local u)->S.notMember u xs
  RecordField b _ | isRoot xs b->True
  Let y a b | isRoot xs a->projected (S.insert (binderId y) xs) b
  LetPattern p a b | isRoot xs a->projected (bindWhole p xs) b
  Match _ ys alts | any (isRoot xs) ys->all (alternative ys) alts
  MatchTail _ ys alts k | any (isRoot xs) ys->all (alternative ys) alts && projected xs k
  _->all (projected xs) (kids e)
  where
    alternative ys (Alternative ps gs body)=let rs=altRoots xs ys ps in all (guard rs) gs && projected rs body
    guard rs (BoolGuard g)=projected rs g
    guard rs (PatternGuard _ g)=isRoot rs g || projected rs g

-- The product a value is, when it is written in place.
productOf :: Expr -> Maybe Product
productOf e=case exprNode x of
  Construct n xs@(_:_)->Just (Product (ConstructorShape n) (length xs))
  TupleValue xs@(_:_)->Just (Product TupleShape (length xs))
  RecordValue fs@(_:_) | Just row<-closedRow (exprType x),length row==length fs->Just (Product (RecordShape (map fst row)) (length fs))
  RecordUpdate {} | Just row@(_:_)<-closedRow (exprType x)->Just (Product (RecordShape (map fst row)) (length row))
  PlannedUpdate {} | Just row@(_:_)<-closedRow (exprType x)->Just (Product (RecordShape (map fst row)) (length row))
  -- an open row with one layout: the plan names the fields it writes
  PlannedUpdate _ (UpdatePlan _ [UpdateBranch _ fs@(_:_)])->Just (Product (RecordShape (map fst fs)) (length fs))
  ReuseCell _ y->productOf y
  _->Nothing
  where x=unNote e

-- Only exits that build a product establish freshness; a failure does not
-- return. Differing shapes and a bare local are refused.
freshShape :: Expr -> Maybe Product
freshShape e
  | not (bounded 256 e)=Nothing
  | otherwise=case S.toList <$> shapes e of
      Just [p] | productWidth p<=64->Just p
      _->Nothing
  where
    shapes x=case exprNode x of
      Note y->shapes y
      Let _ _ b->shapes b
      LetPattern _ _ b->shapes b
      Sequence _ b->shapes b
      If _ a b->S.union <$> shapes a <*> shapes b
      Match _ _ alts->S.unions <$> traverse (\(Alternative _ _ arm)->shapes arm) alts
      MatchTail _ _ alts k->S.unions <$> traverse shapes (k:[arm | Alternative _ _ arm<-alts])
      _ | failing x->Just S.empty
        | otherwise->S.singleton <$> productOf x

-- A value the erased optimizer computes in registers when it is only taken
-- apart: lets and tests of cheap values around one product of cheap fields.
-- An approximation from above: a local it leaves out is reused by the
-- erased pass as before.
cheapTree :: Expr -> Bool
cheapTree e=bounded 64 e && cheapBranches e

-- The same at any size: a tree that is not copied (a local pack,
-- Core.Typed.LocalProducts.localPacksClosed).
cheapBranches :: Expr -> Bool
cheapBranches=tree
  where
    tree x=case exprNode x of
      Note y->tree y
      Let _ a b->cheap a && tree b
      If c a b->cheap c && tree a && tree b
      Match CaseMatch [s] alts->cheap s && and [tree arm | Alternative _ [] arm<-alts] && all (\(Alternative _ gs _)->null gs) alts
      MatchTail CaseMatch [s] alts k->cheap s && and [tree arm | Alternative _ [] arm<-alts] && all (\(Alternative _ gs _)->null gs) alts && tree k
      _ | failing x->True
        | Just _<-productOf x->all cheap (kids x)
        | otherwise->False
    cheap x=case exprNode x of
      Note y->cheap y
      Var _->True
      IntValue _->True
      BoolValue _->True
      EntryTick->True
      BoolTest _ y->cheap y
      RecordField y _->cheap y
      Let _ a b->cheap a && cheap b
      If c a b->cheap c && cheap a && cheap b
      Apply f b | Apply g a<-exprNode (unNote f),Var (Global op _)<-exprNode (unNote g),
                  op `elem` ["+","-","*","/","==","!=","<",">","<=",">="]->cheap a && cheap b
      _->False

local :: Expr -> Maybe BinderId
local e=case exprNode (unNote e) of
  Var (Local u)->Just u
  _->Nothing

isRoot :: S.Set BinderId -> Expr -> Bool
isRoot roots e=maybe False (`S.member` roots) (local e)

mentions :: S.Set BinderId -> Expr -> Bool
mentions roots e=any (`S.member` roots) (localUses e)

-- A pattern that binds the whole value names the root again.
bindWhole :: Pattern -> S.Set BinderId -> S.Set BinderId
bindWhole p roots=case patNode p of
  Bind b->S.insert (binderId b) roots
  _->roots

altRoots :: S.Set BinderId -> [Expr] -> [Pattern] -> S.Set BinderId
altRoots roots xs ps=foldr bindWhole roots [p | (x,p)<-zip xs ps,isRoot roots x]

planExprs :: UpdatePlan -> [Expr]
planExprs plan=getConst (mapUpdateM (\c->Const [c]) plan)

-- Does evaluating the expression run something that may reset the pool?
resets :: S.Set String -> Expr -> Bool
resets resetting=go
  where
    go e=case exprNode e of
      CallRegion _->True
      Var (Global f _)->S.member f resetting
      ClosureValue (CodeId l) _->S.member l resetting
      CodeCall (CodeId l) _ xs->S.member (served l) resetting || any go xs
      JoinCall (CodeId l) _ xs->S.member l resetting || any go xs
      Apply {}->let (h,args)=spine e [] in dynamic h || any go (h:args)
      Lambda {}->True
      ResultPipe {}->True
      VectorReadPair {}->True
      VectorBuild b x->S.member (builderRuntimeName b) resetting || go x
      ListValue xs->S.member "Cons" resetting || S.member "Nil" resetting || any go xs
      _->any go (kids e)
    spine x acc=case exprNode x of
      Apply f a->spine f (a:acc)
      _->(x,acc)
    -- a consuming worker runs its definition's body
    served l | consuming (CodeId l)=drop 1 (dropWhile (/='.') (drop (length "$worker.consume.") l))
             | otherwise=l
    -- a call through a value may be a call of anything
    dynamic h=case exprNode (unNote h) of
      Var (Global _ _)->False
      ClosureValue {}->False
      _->True

-- Fields may escape: a new cell is not reachable from the values it was
-- built from. Every other use of a root is refused.
readsOnly :: S.Set BinderId -> Expr -> Bool
readsOnly roots e=case exprNode e of
  Var (Local u)->S.notMember u roots
  Note x->readsOnly roots x
  RecordField b (_:_) | isRoot roots b->True
  RecordUpdate b fs | isRoot roots b->all (readsOnly roots . snd) fs
  PlannedUpdate b plan | isRoot roots b->all (readsOnly roots) (planExprs plan)
  Let y a b | isRoot roots a->readsOnly (S.insert (binderId y) roots) b
  LetPattern p a b | isRoot roots a->readsOnly (bindWhole p roots) b
  Match _ xs alts->all scrutinee xs && all (alternative xs) alts
  MatchTail _ xs alts k->all scrutinee xs && all (alternative xs) alts && readsOnly roots k
  ClosureValue _ cs->all (`S.notMember` roots) cs
  CodeCall _ cs xs->all (`S.notMember` roots) cs && all (readsOnly roots) xs
  JoinCall _ cs xs->all (`S.notMember` roots) cs && all (readsOnly roots) xs
  Lambda _ b->not (mentions roots b)
  ListBuilder r c x->S.notMember r roots && S.notMember c roots && readsOnly roots x
  ReuseCell r x->S.notMember r roots && readsOnly roots x
  _->all (readsOnly roots) (kids e)
  where
    scrutinee x=isRoot roots x || readsOnly roots x
    alternative xs (Alternative ps gs body)=guards (altRoots roots xs ps) gs
      where
        guards rs []=readsOnly rs body
        guards rs (BoolGuard g:rest)=readsOnly rs g && guards rs rest
        guards rs (PatternGuard p g:rest)
          | isRoot rs g=guards (bindWhole p rs) rest
          | otherwise=readsOnly rs g && guards rs rest

quiet :: S.Set String -> S.Set BinderId -> Expr -> Bool
quiet resetting roots e=readsOnly roots e && not (resets resetting e)

-- The arms of a match whose scrutinees and guards only read the roots, each
-- body rewritten under the names its patterns give the roots.
arms :: S.Set String -> (S.Set BinderId -> Expr -> Maybe Expr) -> S.Set BinderId -> [Expr] -> [Alternative] -> Maybe [Alternative]
arms resetting f roots xs alts
  | all (\x->isRoot roots x || quiet resetting roots x) xs=traverse one alts
  | otherwise=Nothing
  where
    one (Alternative ps gs body)=do
      rs<-guards (altRoots roots xs ps) gs
      Alternative ps gs <$> f rs body
    guards rs []=Just rs
    guards rs (BoolGuard g:rest) | quiet resetting rs g=guards rs rest
    guards rs (PatternGuard p g:rest)
      | isRoot rs g=guards (bindWhole p rs) rest
      | quiet resetting rs g=guards rs rest
    guards _ _=Nothing

-- Every path that returns hands back the root's cell: the root itself, or a
-- product of its shape built over it. A value that hands the cell to a `let`
-- makes that local the next root, when nothing after it names the old one.
consume :: Env -> BinderId -> S.Set BinderId -> Product -> Expr -> Maybe Expr
consume env root roots shape e=case exprNode e of
  Note x->put . Note <$> again roots x
  Var (Local y) | S.member y roots->Just e
  Construct {} | productOf e==Just shape,all ro (kids e)->Just (over root)
  TupleValue {} | productOf e==Just shape,all ro (kids e)->Just (over root)
  RecordValue {} | productOf e==Just shape,all ro (kids e)->Just (over root)
  -- an update of the root tests the root's own layout
  RecordUpdate b fs | Just y<-local b,S.member y roots,all (ro . snd) fs->Just (over y)
  PlannedUpdate b plan | Just y<-local b,S.member y roots,all ro (planExprs plan)->Just (over y)
  Let y a b
    | isRoot roots a->put . Let y a <$> again (S.insert (binderId y) roots) b
    | ro a->put . Let y a <$> again roots b
    | not (mentions roots b)->do
        a'<-again roots a
        put . Let y a' <$> consume env (binderId y) (S.singleton (binderId y)) shape b
  LetPattern p a b
    | isRoot roots a->put . LetPattern p a <$> again (bindWhole p roots) b
    | ro a->put . LetPattern p a <$> again roots b
  Sequence a b | ro a->put . Sequence a <$> again roots b
  If c a b | ro c->(\a' b'->put (If c a' b')) <$> again roots a <*> again roots b
  Match style xs alts->put . Match style xs <$> arms (envResetting env) again roots xs alts
  MatchTail style xs alts k->(\alts' k'->put (MatchTail style xs alts' k')) <$> arms (envResetting env) again roots xs alts <*> again roots k
  Fail _->Just e
  -- the cell is handed to a callee whose worker builds its result over it
  _ | Just (DefinitionCallee f,args)<-calleeOf e,Just plan<-M.lookup f (envPlans env),planShape plan==shape,
      length args==planArity plan,isRoot roots (args!!planSlot plan),
      and [ro a | (j,a)<-zip [0..] args,j/=planSlot plan],
      maybe True (\c->either (const False) (const True) (checkInstance c [] (foldr (TFn . exprType) (exprType e) args))) (planContract plan)->
        Just (put (CodeCall (planKey plan) [] args))
  _->Nothing
  where
    put node=e {exprNode=node}
    over y=e {exprNode=ReuseCell y e}
    ro=quiet (envResetting env) roots
    again rs=consume env root rs shape

-- The argument `depth` applications down the spine, replaced.
setArg :: Int -> Expr -> Expr -> Expr
setArg depth new e=case exprNode e of
  Apply f a | depth==0->e {exprNode=Apply f new}
            | otherwise->e {exprNode=Apply (setArg (depth-1) new f) a}
  _->e

spine :: Expr -> [Expr] -> (Expr,[Expr])
spine x acc=case exprNode x of
  Apply f a->spine f (a:acc)
  _->(x,acc)

-- The root's last use may feed any continuation. That does not show the
-- whole expression returns the root's cell, so this is kept apart from
-- `consume`, whose result may be the next root.
useRoot :: Env -> BinderId -> S.Set BinderId -> Product -> Expr -> Maybe Expr
useRoot env root roots shape e=case consume env root roots shape e of
  Just out->Just out
  Nothing->case exprNode e of
    Note x->put . Note <$> again roots x
    Let y a b
      | isRoot roots a->put . Let y a <$> again (S.insert (binderId y) roots) b
      | ro a->put . Let y a <$> again roots b
      | not (mentions roots b)->do
          a'<-consume env root roots shape a
          Just (put (Let y a' (tryRoot env (binderId y) shape b)))
    LetPattern p a b
      | isRoot roots a->put . LetPattern p a <$> again (bindWhole p roots) b
      | ro a->put . LetPattern p a <$> again roots b
    Sequence a b | ro a->put . Sequence a <$> again roots b
    If c a b | ro c->(\a' b'->put (If c a' b')) <$> again roots a <*> again roots b
    Match style xs alts | Just alts'<-arms (envResetting env) again roots xs alts->Just (put (Match style xs alts'))
    MatchTail style xs alts k | Just alts'<-arms (envResetting env) again roots xs alts,Just k'<-again roots k->Just (put (MatchTail style xs alts' k'))
    _ | ro e->Just e
    -- the root's last use is an argument that hands the cell on (to a
    -- consuming worker, or a product built over it): the other
    -- arguments do not name the root and reset nothing, whatever order
    -- they are evaluated in
    Apply {} | (h,args)<-spine e [],Var (Global _ _)<-exprNode (unNote h),
               [(k,a)]<-[(k,a) | (k,a)<-zip [0..] args,mentions roots a],
               and [ro x | (j,x)<-zip [0..] args,j/=k]->do
      a'<-consume env root roots shape a
      if marks a'>marks a then Just (setArg (length args-1-k) a' e) else Nothing
    _->Nothing
  where
    put node=e {exprNode=node}
    ro=quiet (envResetting env) roots
    again rs=useRoot env root rs shape
