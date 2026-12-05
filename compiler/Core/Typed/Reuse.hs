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
-- Fields are evaluated before the store (Codegen.Lower), so a field may read
-- the cell it is written into.
--
-- Not here yet, and still found by the erased pass that runs after erasure:
-- consuming workers (a callee that rebuilds its argument in place), list
-- spines, elements and owned maps.
module Core.Typed.Reuse (reuseClosed) where
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Walk
import Core.Typed.FieldWorkers (Product(..),Shape(..),closedRow,failing,unNote)
import Core.Identity (BinderId(..),Namespace(..))
import Type.Syntax (Scheme(..))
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
-- `scalarized`: the widths whose cheap local products the erased optimizer
-- keeps in registers (Core.Opt.Pipeline.localProductsWith); such a local
-- needs no cell, so it is not made a root.
reuseClosed :: Namespace -> TypeContext -> (Int -> Bool) -> S.Set String -> ClosedFunction -> Either String (ClosedFunction,Int)
reuseClosed (Namespace ns) types scalarized resetting input=do
  let (root,next)=function start (closedRoot input)
      (codes,_)=runState (traverse (\c->state (code c)) (closedCode input)) next
      changed=snd root || any snd (M.elems codes)
  if not changed then pure (input,0) else do
    result<-rewriteClosed types (\_ _->Right (fst root,M.map fst codes)) input
    pure (result,total result-total input)
  where
    owner=functionName (closedRoot input)
    space=ns++"/reuse/"++owner
    everyBinder=concat [functionParameters f++allBinders (functionBody f) | f<-closedRoot input:map codeAsFunction (M.elems (closedCode input))]
    start=1+maximum (0:[n | b<-everyBinder,BinderId (Namespace s) n<-[binderId b],s==space])
    function n f=let (body,n')=one n (functionName f) (functionBody f) in ((f {functionBody=body},sites body>sites (functionBody f)),n')
    code c n=let CodeId name=codeId c
                 (body,n')=one n name (codeBody c)
             in ((c {codeBody=body},sites body>sites (codeBody c)),n')
    one n name body
      | "$worker.ret" `isPrefixOf` name || builder body=(body,n)
      | otherwise=runState (rewrite (Namespace space) owner scalarized resetting body) n
    total f=sum (map sites (functionBody (closedRoot f):map codeBody (M.elems (closedCode f))))

sites :: Expr -> Int
sites e=length [() | x<-nodes e,ReuseCell {}<-[exprNode x]]

builder :: Expr -> Bool
builder e=or [True | x<-nodes e,case exprNode x of ListBuilder {}->True;SetField {}->True;_->False]

kids :: Expr -> [Expr]
kids e=getConst (mapChildrenM (\c->Const [c]) e)

nodes :: Expr -> [Expr]
nodes e=e:concatMap nodes (kids e)

bounded :: Int -> Expr -> Bool
bounded n e=length (take (n+1) (nodes e))<=n

rewrite :: Namespace -> String -> (Int -> Bool) -> S.Set String -> Expr -> State Int Expr
rewrite space owner scalarized resetting=go
  where
    go :: Expr -> State Int Expr
    go e=case exprNode e of
      -- a uniqueness proof never moves into a closure
      Lambda {}->pure e
      Let x a b->do
        a'<-go a
        b'<-go b
        pure e {exprNode=Let x a' (maybe b' (\shape->tryRoot resetting (binderId x) shape b') (root a'))}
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
            tried=tryRoot resetting uid shape body
        if sites tried>sites body then put (n+1) >> pure (plain {exprNode=Let x a tried}) else pure plain

tryRoot :: S.Set String -> BinderId -> Product -> Expr -> Expr
tryRoot resetting x shape b
  | bounded 256 b=fromMaybe b (useRoot resetting x (S.singleton x) shape b)
  | otherwise=b

-- The product a value is, when it is written in place.
productOf :: Expr -> Maybe Product
productOf e=case exprNode x of
  Construct n xs@(_:_)->Just (Product (ConstructorShape n) (length xs))
  TupleValue xs@(_:_)->Just (Product TupleShape (length xs))
  RecordValue fs@(_:_) | Just row<-closedRow (exprType x),length row==length fs->Just (Product (RecordShape (map fst row)) (length fs))
  RecordUpdate {} | Just row@(_:_)<-closedRow (exprType x)->Just (Product (RecordShape (map fst row)) (length row))
  PlannedUpdate {} | Just row@(_:_)<-closedRow (exprType x)->Just (Product (RecordShape (map fst row)) (length row))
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
cheapTree e=bounded 64 e && tree e
  where
    tree x=case exprNode x of
      Note y->tree y
      Let _ a b->cheap a && tree b
      If c a b->cheap c && tree a && tree b
      Match CaseMatch [s] alts->cheap s && and [tree arm | Alternative _ [] arm<-alts] && all (\(Alternative _ gs _)->null gs) alts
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
      CodeCall (CodeId l) _ xs->S.member l resetting || any go xs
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
consume :: S.Set String -> BinderId -> S.Set BinderId -> Product -> Expr -> Maybe Expr
consume resetting root roots shape e=case exprNode e of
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
        put . Let y a' <$> consume resetting (binderId y) (S.singleton (binderId y)) shape b
  LetPattern p a b
    | isRoot roots a->put . LetPattern p a <$> again (bindWhole p roots) b
    | ro a->put . LetPattern p a <$> again roots b
  Sequence a b | ro a->put . Sequence a <$> again roots b
  If c a b | ro c->(\a' b'->put (If c a' b')) <$> again roots a <*> again roots b
  Match style xs alts->put . Match style xs <$> arms resetting again roots xs alts
  MatchTail style xs alts k->(\alts' k'->put (MatchTail style xs alts' k')) <$> arms resetting again roots xs alts <*> again roots k
  Fail _->Just e
  _->Nothing
  where
    put node=e {exprNode=node}
    over y=e {exprNode=ReuseCell y e}
    ro=quiet resetting roots
    again rs=consume resetting root rs shape

-- The root's last use may feed any continuation. That does not show the
-- whole expression returns the root's cell, so this is kept apart from
-- `consume`, whose result may be the next root.
useRoot :: S.Set String -> BinderId -> S.Set BinderId -> Product -> Expr -> Maybe Expr
useRoot resetting root roots shape e=case consume resetting root roots shape e of
  Just out->Just out
  Nothing->case exprNode e of
    Note x->put . Note <$> again roots x
    Let y a b
      | isRoot roots a->put . Let y a <$> again (S.insert (binderId y) roots) b
      | ro a->put . Let y a <$> again roots b
      | not (mentions roots b)->do
          a'<-consume resetting root roots shape a
          Just (put (Let y a' (tryRoot resetting (binderId y) shape b)))
    LetPattern p a b
      | isRoot roots a->put . LetPattern p a <$> again (bindWhole p roots) b
      | ro a->put . LetPattern p a <$> again roots b
    Sequence a b | ro a->put . Sequence a <$> again roots b
    If c a b | ro c->(\a' b'->put (If c a' b')) <$> again roots a <*> again roots b
    Match style xs alts | Just alts'<-arms resetting again roots xs alts->Just (put (Match style xs alts'))
    MatchTail style xs alts k | Just alts'<-arms resetting again roots xs alts,Just k'<-again roots k->Just (put (MatchTail style xs alts' k'))
    _ | ro e->Just e
      | otherwise->Nothing
  where
    put node=e {exprNode=node}
    ro=quiet resetting roots
    again rs=useRoot resetting root rs shape
