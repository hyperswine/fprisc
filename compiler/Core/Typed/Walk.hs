-- Intent: Shared traversal, reference-folding, binder-pinning, and hygiene
-- renaming utilities over typed Core. Keeps the distinction between direct
-- calls and retained closures and centralizes which locals require lexical
-- snapshots (`pinnedLocals`) so inlining, normalization, and result-size
-- analyses do not drift.
module Core.Typed.Walk (SymbolReference(..), foldReferences, referencedGlobals, referencedCode, referencedNames, reachableTwins, mapChildrenM, mapUpdateM, localUses, pinnedLocals, allBinders, renameUses, renameBinders,renameBinderNames) where
import Core.Typed.Syntax
import Core.Identity (BinderId)
import Data.Functor.Const (Const(..))
import Control.Monad.Identity
import Data.List (nub)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

{-# INLINABLE mapChildrenM #-}
mapChildrenM :: Applicative m => (Expr -> m Expr) -> Expr -> m Expr
mapChildrenM f e = (\node -> e {exprNode=node}) <$> case exprNode e of
  Apply a b->Apply <$> f a <*> f b
  Lambda ps b->Lambda ps <$> f b
  Let p a b->Let p <$> f a <*> f b
  LetRec p a b->LetRec p <$> f a <*> f b
  If a b c->If <$> f a <*> f b <*> f c
  BoolTest b x->BoolTest b <$> f x
  Note x->Note <$> f x
  Construct n xs->Construct n <$> traverse f xs
  TupleValue xs->TupleValue <$> traverse f xs
  ListValue xs->ListValue <$> traverse f xs
  RecordValue fs->RecordValue <$> traverse (\(n,x)->(,) n <$> f x) fs
  RecordField x p->(`RecordField` p) <$> f x
  RecordUpdate x fs->RecordUpdate <$> f x <*> traverse (\(p,y)->(,) p <$> f y) fs
  PlannedUpdate x plan->PlannedUpdate <$> f x <*> mapUpdateM f plan
  ResultPipe a b->ResultPipe <$> f a <*> f b
  Sequence a b->Sequence <$> f a <*> f b
  LetPattern p a b->LetPattern p <$> f a <*> f b
  Match s xs as->Match s <$> traverse f xs <*> traverse alt as
  MatchTail s xs as k->MatchTail s <$> traverse f xs <*> traverse alt as <*> f k
  JoinCall label captures xs->JoinCall label captures <$> traverse f xs
  CodeCall label captures xs->CodeCall label captures <$> traverse f xs
  VectorBuild b x->VectorBuild b <$> f x
  VectorReadPair op xs v->VectorReadPair op <$> traverse f xs <*> f v
  CallRegion x->CallRegion <$> f x
  ListBuilder root cursor x->ListBuilder root cursor <$> f x
  SetField base index value->SetField <$> f base <*> pure index <*> f value
  ReuseCell root x->ReuseCell root <$> f x
  LocalPack x->LocalPack <$> f x
  n->pure n
  where
    alt (Alternative ps gs b)=Alternative ps <$> traverse guard gs <*> f b
    guard (BoolGuard x)=BoolGuard <$> f x
    guard (PatternGuard p x)=PatternGuard p <$> f x

{-# INLINABLE mapUpdateM #-}
mapUpdateM :: Applicative m => (Expr -> m Expr) -> UpdatePlan -> m UpdatePlan
mapUpdateM f (UpdatePlan roots branches)=UpdatePlan roots <$> traverse branch branches
  where
    branch (UpdateBranch tid fields)=UpdateBranch tid <$> traverse (\(n,x)->(,) n <$> field x) fields
    field KeepField=pure KeepField
    field (ReplaceField x)=ReplaceField <$> f x
    field (NestedUpdate p)=NestedUpdate <$> mapUpdateM f p

-- Closures retain code without calling it. Keep that distinction for analyses
-- such as result-size proofs that depend only on values and executed calls.
data SymbolReference = GlobalValue String | DirectCall CodeId | DirectJoin CodeId | ClosureReference CodeId

foldReferences :: Monoid a => (SymbolReference -> a) -> Expr -> a
foldReferences collect = walk
  where
    walk e = here (exprNode e) <> getConst (mapChildrenM (Const . walk) e)
    here (Var (Global name _)) = collect (GlobalValue name)
    here (CodeCall key _ _) = collect (DirectCall key)
    here (JoinCall key _ _) = collect (DirectJoin key)
    here (ClosureValue key _) = collect (ClosureReference key)
    here _ = mempty

referencedGlobals :: Expr -> S.Set String
referencedGlobals = foldReferences globals
  where globals (GlobalValue name) = S.singleton name
        globals _ = S.empty

referencedCode :: Expr -> S.Set CodeId
referencedCode = foldReferences code
  where code (GlobalValue _) = S.empty
        code (DirectCall k) = S.singleton k
        code (DirectJoin k) = S.singleton k
        code (ClosureReference k) = S.singleton k

referencedNames :: Expr -> S.Set String
referencedNames = foldReferences name
  where name (GlobalValue n) = S.singleton n
        name (DirectCall (CodeId n)) = S.singleton n
        name (DirectJoin (CodeId n)) = S.singleton n
        name (ClosureReference (CodeId n)) = S.singleton n

-- Generated list and map workers are entered via CodeCall. Traverse only
-- generated candidates, since other callees have independent owners.
reachableTwins :: M.Map CodeId CodeFunction -> [Expr] -> S.Set CodeId
reachableTwins candidates roots = visit S.empty (foldMap calls roots)
  where
    calls = foldReferences direct
    direct (DirectCall k) | M.member k candidates = S.singleton k
    direct _ = S.empty
    visit seen pending
      | S.null pending = seen
      | otherwise =
          let seen' = seen <> pending
              more = foldMap (calls . codeBody . (candidates M.!)) pending
          in visit seen' (S.difference more seen')

localUses :: Expr -> [BinderId]
localUses = nub . go S.empty
  where
    bind ps scope=scope `S.union` S.fromList (map binderId ps)
    go scope e=case exprNode e of
      Var (Local uid)->[uid | uid `S.notMember` scope]
      ClosureValue _ captures->filter (`S.notMember` scope) captures
      JoinCall _ captures xs->filter (`S.notMember` scope) captures++concatMap (go scope) xs
      CodeCall _ captures xs->filter (`S.notMember` scope) captures++concatMap (go scope) xs
      ReuseCell root x->[root | root `S.notMember` scope]++go scope x
      Lambda ps b->go (bind ps scope) b
      Let p a b->go scope a++go (bind [p] scope) b
      LetRec p a b->let scoped=bind [p] scope in go scoped a++go scoped b
      LetPattern p a b->go scope a++go (bind (patternBinders p) scope) b
      Match _ xs as->concatMap (go scope) xs++concatMap (alt scope) as
      MatchTail _ xs as k->concatMap (go scope) xs++concatMap (alt scope) as++go scope k
      _->getConst (mapChildrenM (Const . go scope) e)
    alt scope (Alternative ps gs b)=guards (bind (concatMap patternBinders ps) scope) gs
      where
        guards s []=go s b
        guards s (BoolGuard x:rest)=go s x++guards s rest
        guards s (PatternGuard p x:rest)=go s x++guards (bind (patternBinders p) s) rest

-- These protocols require a lexical snapshot, rather than an arbitrary pure
-- expression. Keep this constraint shared by inlining and normalization.
pinnedLocals :: Expr -> S.Set BinderId
pinnedLocals e=(case exprNode e of
  ClosureValue _ ids->S.fromList ids
  CodeCall _ ids _->S.fromList ids
  JoinCall _ ids _->S.fromList ids
  MatchTail _ xs _ _->S.fromList [uid | x<-xs,Var (Local uid)<-[exprNode x]]
  VectorReadPair _ _ x->S.fromList [uid | Var (Local uid)<-[exprNode x]]
  ReuseCell root _->S.singleton root
  _->S.empty)<>getConst (mapChildrenM (Const . pinnedLocals) e)

allBinders :: Expr -> [Binder]
allBinders e = here++getConst (mapChildrenM (Const . allBinders) e)
  where
    here=case exprNode e of
      Lambda ps _->ps
      Let p _ _->[p]
      LetRec p _ _->[p]
      LetPattern p _ _->patternBinders p
      Match _ _ as->concatMap alt as
      MatchTail _ _ as _->concatMap alt as
      _->[]
    alt (Alternative ps gs _)=concatMap patternBinders ps++concat [patternBinders p | PatternGuard p _<-gs]

renameUses :: M.Map BinderId BinderId -> Expr -> Expr
renameUses names e=runIdentity $ do
  child<-mapChildrenM (pure . renameUses names) e
  pure child {exprNode=case exprNode child of
    Var (Local uid)->Var (Local (name uid))
    ClosureValue label captures->ClosureValue label (map name captures)
    JoinCall label captures xs->JoinCall label (map name captures) xs
    ListBuilder root cursor x->ListBuilder (name root) (name cursor) x
    ReuseCell root x->ReuseCell (name root) x
    CodeCall label captures xs->CodeCall label (map name captures) xs
    n->n}
  where name uid=M.findWithDefault uid uid names

-- Clone introduced identities as well as their uses. Free lexical identities
-- are deliberately absent from the map and remain references to the caller.
renameBinders :: M.Map BinderId BinderId -> Expr -> Expr
renameBinders names = mapIntroduced binder . renameUses names
  where
    binder b=b {binderId=M.findWithDefault (binderId b) (binderId b) names}

-- Display names are not references. Hygiene changes binders alone; their
-- identity-based uses and captured identities keep the same resolution.
renameBinderNames :: M.Map BinderId String -> Expr -> Expr
renameBinderNames names=mapIntroduced (\b->case M.lookup (binderId b) names of Nothing->b;Just name->b {binderName=name})

mapIntroduced :: (Binder -> Binder) -> Expr -> Expr
mapIntroduced binder=go
  where
    pattern' p=p {patNode=case patNode p of
      Bind b->Bind (binder b)
      ConstructorPattern n ps->ConstructorPattern n (map pattern' ps)
      TuplePattern ps->TuplePattern (map pattern' ps)
      RecordPattern fs->RecordPattern [(n,binder b) | (n,b)<-fs]
      n->n}
    guard (PatternGuard p x)=PatternGuard (pattern' p) x
    guard g=g
    alt (Alternative ps gs b)=Alternative (map pattern' ps) (map guard gs) b
    go e=let child=runIdentity (mapChildrenM (pure . go) e) in child {exprNode=case exprNode child of
      Lambda ps b->Lambda (map binder ps) b
      Let p a b->Let (binder p) a b
      LetRec p a b->LetRec (binder p) a b
      LetPattern p a b->LetPattern (pattern' p) a b
      Match s xs as->Match s xs (map alt as)
      MatchTail s xs as k->MatchTail s xs (map alt as) k
      n->n}
