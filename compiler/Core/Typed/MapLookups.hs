-- Lookups by a known comparator, on typed Core (the erased Reuse lookup
-- twins before it; docs/2026-12-06-PIPELINE-STEP-6-MAP-LOOKUPS.md).
--
-- std/map's walkers (getGo, getOrGo, memberGo) take the map's comparator
-- as a parameter and call it at every node they pass, through the generic
-- apply. A map's comparator is the one of the empty map it started from.
-- The comparators an artifact's empty maps start from that are global
-- functions are its candidates, in two ranks: first what Map.strings and
-- Map.ints name and a global that `empty` is applied to (the empty maps
-- the code asks for by name), then a global that `fromList` or
-- `fromDistinctAscList` is applied to and a global in the comparator field
-- of a Map built outside std/map (an `empty` inlined, often from another
-- module's code). A saturated walker call whose comparator is a local c,
-- with exactly one candidate g of c's type in the first rank that has one,
-- becomes
--
--     if $fnIs c g then walker g ... else walker c ...
--
-- $fnIs answers at run time whether c is g itself: the same code, nothing
-- captured. The first call has a known function argument, so callback
-- specialization clones the walker with g in it and the inliner inlines g
-- into the clone: no generic apply, and the Ordering g answers is taken
-- apart where it is built. The test makes the rewrite hold for every map,
-- whatever the candidates are: when it passes, c and g are the same
-- function; a map built with any other comparator takes the general walk.
-- The candidates only decide where the test pays. A call in a polymorphic
-- function, whose comparator's type is a type variable, is left alone:
-- typed Core cannot say that the candidate's type is the variable's.
module Core.Typed.MapLookups (stdMapHashes,mapTypesOf,mapValueName,scanFunction,comparatorCandidates,mapLookupsClosed,ownedByMap,originalOfMap) where
import Core.Typed.Syntax
import Core.Typed.Close (ClosedFunction,closedRoot,closedCode,mapClosedChanged)
import Core.Typed.Walk (mapChildrenM)
import Core.Typed.Verify (instanceOf)
import Type.Syntax
import Ownership.Shape (isLin)
import Ownership.TypeShape (linShapeT)
import Control.Monad (foldM,guard)
import Control.Monad.Writer.Strict
import Data.Monoid (Any(..))
import Data.Functor.Const (Const(..))
import Data.List (find,foldl',isInfixOf,isPrefixOf)
import Data.Maybe (listToMaybe)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- std/map, known by its definitions in the image: a module that defines
-- insGo and balance (or altGo), as the erased pass knew it
stdMapHashes :: S.Set String -> S.Set String
stdMapHashes names=S.fromList [h | n<-S.toList names,Just h<-[hashOf ["insGo"] n],
  S.member ("balance@"++h) names || S.member ("altGo@"++h) names]

-- the Map type of each std/map module: what its `empty` answers, from the
-- first of the schemes that declares it
mapTypesOf :: S.Set String -> [M.Map String Scheme] -> S.Set String
mapTypesOf hashes schemes=S.fromList [t | h<-S.toList hashes,
  Just (Forall _ _ ty)<-[listToMaybe [sc | m<-schemes,Just sc<-[M.lookup ("empty@"++h) m]]],Just t<-[resultHead ty]]
  where
    resultHead t=case t of
      TFn _ r->resultHead r
      TAp f _->resultHead f
      TC name->Just name
      _->Nothing

-- a definition of std/map itself, or a clone or worker made from one
-- (`$typed.mono.getGo@h.1`): no lookup in it is rewritten
ownedByMap :: S.Set String -> String -> Bool
ownedByMap hashes name=any (\h->('@':h) `isInfixOf` name) (S.toList hashes)

-- a definition of std/map as written: its comparators are its parameters
originalOfMap :: S.Set String -> String -> Bool
originalOfMap hashes name=case break (=='@') name of
  (base,'@':h)->S.member h hashes && not ("$" `isPrefixOf` base)
  _->False

-- Map.strings and Map.ints, values of std/map: a candidate's root
mapValueName :: S.Set String -> String -> Bool
mapValueName hashes n=maybe False (`S.member` hashes) (hashOf ["strings","ints"] n)

-- the candidates of the functions together, by rank
comparatorCandidates :: S.Set String -> S.Set String -> (String -> Maybe Int) -> M.Map String Expr -> [[Expr]] -> (M.Map String Scheme,M.Map String Scheme)
comparatorCandidates hashes mapTypes arities roots functions=(M.unions [a | (a,_,_)<-found],M.unions [b | (_,b,_)<-found])
  where found=map (scanFunction hashes mapTypes arities roots) functions

-- One walk over a function's bodies: its candidates by rank, with their
-- schemes, and whether it names a walker (the rewrite looks at no other
-- function). `roots` holds the checked bodies of Map.strings and Map.ints
-- (values: they have no closed definition); `arities`, the linked arities
-- (a candidate is a global function: a value of one would hold a closure
-- $fnIs never matches). A comparator is read through the locals bound to
-- it in the function (the inliner binds `empty`'s parameter to the
-- comparator it was given).
scanFunction :: S.Set String -> S.Set String -> (String -> Maybe Int) -> M.Map String Expr -> [Expr] -> (M.Map String Scheme,M.Map String Scheme,Bool)
scanFunction hashes mapTypes arities roots bodies=case foldl' walk (Found M.empty M.empty False) bodies of
  Found a b w->(a,b,w)
  where
    -- the bindings are read only when a comparator is a local
    env=lets bodies
    walk acc e=foldl' walk (here acc e) (getConst (mapChildrenM (\x->Const [x]) e))
    here acc@(Found a b w) e=case exprNode e of
      Var (Global n _)
        | Just h<-hashOf ["strings","ints"] n,S.member h hashes->Found (maybe a (M.union a . rootOf) (M.lookup n roots)) b w
        | Just h<-hashOf walkerNames n,S.member h hashes->Found a b True
      Apply {} | (hd,x:_)<-spine e [],Var (Global n _)<-exprNode hd->
        if maybe False (`S.member` hashes) (hashOf ["empty"] n) then Found (M.union a (known env x)) b w
        else if maybe False (`S.member` hashes) (hashOf ["fromList","fromDistinctAscList"] n) then Found a (M.union b (known env x)) w
        else acc
      Construct _ [x,_,_] | ofMapType (exprType e)->Found a (M.union b (known env x)) w
      _->acc
    rootOf b=case exprNode (result b) of
      Apply {} | (hd,[a])<-spine (result b) [],Var (Global n _)<-exprNode hd,Just h<-hashOf ["empty"] n,S.member h hashes->known (lets [b]) a
      Construct _ [x,_,_]->known (lets [b]) x
      _->M.empty
    result b=case exprNode b of
      Note x->result x
      Let _ _ x->result x
      -- a value's definition: a clause match over no parameters
      Match (FunctionMatch _) [] [Alternative [] [] x]->result x
      _->b
    known m=resolve m (8::Int)
    resolve m d a=case exprNode (unNote a) of
      Var (Global g sc) | maybe False (>0) (arities g)->M.singleton g sc
      Var (Local u) | d>0,Just rhs<-M.lookup u m->resolve m (d-1) rhs
      _->M.empty
    lets bodies=M.fromList (concatMap bindings bodies)
    -- a local and what it is bound to: a let, a pattern binding that names
    -- its whole value, or a match whose clause names a scrutinee whole (an
    -- inlined clause function's parameters)
    bindings e=(case exprNode e of
        Let b rhs _->[(binderId b,rhs)]
        LetPattern p rhs _ | Bind b<-patNode p->[(binderId b,rhs)]
        Match _ ss alts->whole ss alts
        MatchTail _ ss alts _->whole ss alts
        _->[])++getConst (mapChildrenM (Const . bindings) e)
    whole ss alts=[(binderId b,x) | Alternative ps _ _<-alts,(p,x)<-zip ps ss,Bind b<-[patNode p]]
    ofMapType t=case t of
      TAp f _->ofMapType f
      TC name->S.member name mapTypes
      _->False

-- what a function's walk has found so far
data Found=Found !(M.Map String Scheme) !(M.Map String Scheme) !Bool

-- the walkers: their names, arities and the comparator's position
walkers :: [(String,Int,Int)]
walkers=[("getGo",3,0),("getOrGo",4,1),("memberGo",3,0)]

walkerNames :: [String]
walkerNames=map (\(b,_,_)->b) walkers

-- Every saturated walker call with a local comparator and one candidate of
-- its type in the first rank that has one (`visible`: the candidates this
-- function's program declares, with its schemes, by rank) gets the test;
-- the number of calls that did.
mapLookupsClosed :: TypeContext -> S.Set String -> [M.Map String Scheme] -> ClosedFunction -> Either String (ClosedFunction,Int)
mapLookupsClosed types@(TypeContext linears _) hashes visible input
  | all M.null visible=pure (input,0)
  | otherwise=do
      (output,changed)<-mapClosedChanged types
        (\f->let (b,c)=rewrite (functionBody f) in Right (f {functionBody=b},c))
        (\f->let (b,c)=rewrite (codeBody f) in Right (f {codeBody=b},c)) input
      pure (output,if changed then tests output-tests input else 0)
  where
    rewrite body=let (b,Any c)=runWriter (go body) in (b,c)
    go :: Expr -> Writer Any Expr
    go e=case site e of
      Just e'->tell (Any True) >> pure e'
      Nothing->mapChildrenM go e
    site e=do
      Apply {}<-Just (exprNode e)
      let (hd,args)=spine e []
      Var (Global n _)<-Just (exprNode hd)
      h<-hashOf walkerNames n
      guard (S.member h hashes)
      (_,arity,i)<-find (\(b,_,_)->n==b++"@"++h) walkers
      guard (length args==arity && all atom args)
      let c=args!!i
          ct=exprType c
      Var (Local _)<-Just (exprNode (unNote c))
      guard (not (isLin (exprShape c)))
      (g,sc)<-case filter (not . null) [[(g,sc) | (g,sc)<-M.toList rank,instanceOf sc ct] | rank<-visible] of
        [one]:_->Just one
        _->Nothing
      let known=value ct (Var (Global g sc))
      fast<-call hd (take i args++[known]++drop (i+1) args)
      test<-call (value (TFn ct (TFn ct tBool)) (Var (Global "$fnIs" fnIsScheme))) [c,known]
      pure e {exprOrigin=Generated,exprNode=If test fast {exprShape=exprShape e} e}
    value t node=Expr t (linShapeT linears t) Generated Nothing node
    call=foldM (\f a->case exprType f of
      TFn _ r->Just (value r (Apply f a))
      _->Nothing)
    atom x=case exprNode x of
      Var _->True
      IntValue _->True
      StringValue _->True
      BoolValue _->True
      Note y->atom y
      _->False
    -- the tests in a function: the calls this pass made
    tests f=sum (map fnIs (functionBody (closedRoot f):map codeBody (M.elems (closedCode f))))
    fnIs e=(case exprNode e of Var (Global "$fnIs" _)->1;_->0)+sum (getConst (mapChildrenM (\x->Const [fnIs x]) e))

fnIsScheme :: Scheme
fnIsScheme=Forall [0] [] (TFn (TV 0) (TFn (TV 0) tBool))

-- the module hash of a name `base@hash` whose base is one of these
hashOf :: [String] -> String -> Maybe String
hashOf bases n=case break (=='@') n of
  (b,'@':h) | b `elem` bases,'@' `notElem` h->Just h
  _->Nothing

spine :: Expr -> [Expr] -> (Expr,[Expr])
spine e args=case exprNode e of
  Apply f a->spine f (a:args)
  Note x->spine x args
  _->(e,args)

unNote :: Expr -> Expr
unNote e=case exprNode e of Note x->unNote x;_->e
