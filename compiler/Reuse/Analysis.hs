{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Reuse.Analysis — Core AST uniqueness/alias/reset analysis and list-spine
-- builder summaries shared by Reuse and Reuse.ListSpine.
module Reuse.Analysis where

import Core.Opt.Normalize (normIn)
import Core.Syntax (Core(..), Prog, Name, packName)
import Core.Primitives (primArities, entryTickName)
import Core.Region.Syntax (Hook(..), hookName)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.List (isPrefixOf)

type Shape = (Int,Int,Int)
type Plans = M.Map String (Int,Shape,Int,String)

reuseView :: Core -> Maybe (String,[Core])
reuseView (CApp (CApp (CVar "$reuse.fresh") (CVar x)) (CMk _ _ fs)) = Just (x,fs)
reuseView _ = Nothing


-- A pool reset frees every object allocated in the pool before it. A reused
-- constructor writes into the old object's memory, so no reuse may span an
-- expression that can reset the pool: Sys.poolReset itself, or a call to a
-- function that reaches one (A.tidy's `boundary`, once inlining brought the
-- match and the rebuilt tuple into one body). A resetting CAF is evaluated at
-- a bare reference, too. Unknown callbacks and opaque foreign entries are
-- barriers: the source may legitimately stop using an old allocation before
-- the callback, while reuse would introduce a new write to it afterwards.
-- See docs/2026-10-27-FOLLOWUPS.md for the conservative supported contract.
poolResetters :: Prog -> S.Set String
poolResetters=poolResettersWith S.empty

-- `planned`: functions known to reset though their bodies do not show it yet
-- (the functions of a planned loop, before the plan is settled).
poolResettersWith :: S.Set String -> Prog -> S.Set String
poolResettersWith planned prog = go initial
  where
    base=planned `S.union` S.fromList ("Sys.poolReset":map hookName [CallLeave,LoopLeave,Cycle,ReceiveLoop])
    -- `$reuse.fresh` is a store, not a call (Core.Typed.Reuse writes it
    -- before this analysis runs); nor is `$product.packN`, a product's
    -- fields in registers (Core.Typed.LocalProducts writes it, slice 6f)
    safe=S.fromList (entryTickName:"$fnIs":"$reuse.fresh":map packName [2..8]++map fst primArities++map hookName [CallPending,SequenceNumber,Open,PoolMark,HasRoom])
    facts=M.map (\(ps,b)->references (S.fromList ps) b) prog
    calls=M.map fst facts
    unknown=S.unions (M.elems calls) S.\\ (M.keysSet prog `S.union` safe)
    initial=base `S.union` unknown `S.union` M.keysSet (M.filter snd facts)
    go known = let next = known `S.union` M.keysSet (M.filter (not . S.null . S.intersection known) calls)
               in if next == known then known else go next
    references bound e=case e of
      CVar f | f `S.notMember` bound->(S.singleton f,False)
      CLet x rhs body->merge (references bound rhs) (references (S.insert x bound) body)
      CLam ps body->references (bound `S.union` S.fromList ps) body
      CApp {}->let (head',args)=spine e
                   dynamic=case head' of CVar f->f `S.member` bound;_->True
               in foldr merge (S.empty,dynamic) (map (references bound) (head':args))
      _->foldr merge (S.empty,False) (map (references bound) (children e))
    merge (a,x) (b,y)=(a `S.union` b,x || y)


-- Only publish arity and the ownership-transferring seed slot. Callers
-- still prove the seed fresh at the actual saturated call site.
spineBuilders :: S.Set Name -> Prog -> M.Map Name (Int,Int)
spineBuilders = spineBuildersWith M.empty

-- Builders publish their seed slot; a function every exit of which returns a
-- fresh spine whatever its arguments publishes slot -1. Fresh exits are Nil, a
-- cons onto a fresh spine, a call to a builder with a fresh seed, a call to
-- another fresh-returning function (a greatest fixed point: tail calls and the
-- region wrappers' inner and cold functions), and a call or loop region's
-- leave around one (its result is copied out or adopted whole). List.reverse
-- (revOnto seeded with Nil) is one; so is a builder that exits through it.
spineBuildersWith :: M.Map Name (Int,Int) -> S.Set Name -> Prog -> M.Map Name (Int,Int)
spineBuildersWith linked resetting definitions = M.union seeded unconditional
  where
    seeded=seededBuilders resetting definitions
    -- the exit walk only descends lets and branches: a looser bound than the
    -- builders' (a TRMC map with its element inlined is often past 256)
    candidates=M.keysSet (M.filterWithKey (\n (ps,b)->not (null ps) && n `notElem` ps && bounded 4096 b) definitions)
    fixed known=let next=S.filter (exitsFresh known) known in if next==known then known else fixed next
    unconditional=M.fromSet (\n->(length (fst (definitions M.! n)),-1)) (fixed (candidates S.\\ M.keysSet seeded))
    exitsFresh known n=let (ps,b)=definitions M.! n in exits known (S.fromList ps) b
    -- a TRMC builder's first step: a fresh cell becomes the cursor worker's
    -- root and cursor (its last two parameters); the worker links fresh cells
    -- behind it and returns the root. No other argument may see the cell.
    exits _ scope (CLet x rhs rest)
      | freshCell rhs,(CVar w,args@(_:_:_))<-spine rest,"$worker.trmc." `isPrefixOf` w,
        S.notMember w scope,[CVar r,CVar c]<-drop (length args-2) args,r==x,c==x,
        not (any (mentions x) (take (length args-2) args))=True
    exits known scope (CLet x _ rest)=exits known (S.insert x scope) rest
    exits known scope (CIf _ a b)=exits known scope a && exits known scope b
    exits known scope e=freshExpr known scope e
    freshExpr known scope e
      | e==CMk 2 0 []=True
      | Just (_,rest)<-consFields definitions scope e=freshExpr known scope rest
      | otherwise=case spine e of
          (CVar f,[_,result]) | f `elem` [hookName CallLeave,hookName LoopLeave], S.notMember f scope,
                                M.notMember f definitions -> freshExpr known scope result
          (CVar f,args) | S.notMember f scope -> case M.lookup f definitions of
            Just ([],CMk 2 0 []) -> null args
            Just (ps,_) | length args==length ps ->
              S.member f known || seedFresh (M.lookup f seeded) args
            Just _ -> False
            Nothing -> seedFresh (M.lookup f linked) args
          _ -> False
        where seedFresh (Just (arity,i)) args=length args==arity && (i<0 || freshExpr known scope (args!!i))
              seedFresh Nothing _=False

-- the element-reusing rewrite: the value-producing constructor at e's tail
-- (through lets that only bind and return it, and ticks) is built over h when
-- h has the same layout, and allocated otherwise. The fields are bound first
-- (every read of h happens before the store), and the layout test reads h's
-- header: some field projects h, so h is a constructor. The old element is
-- unique (the spineE family's invariant), so nothing else sees the write.
reuseElement :: String -> Core -> Maybe Core
reuseElement h whole
  | any projects (nodes whole), Just (out,True)<-go whole = Just out
  | otherwise = Nothing
  where
    -- (rewritten, whether some exit now builds over h); every exit is either
    -- a rewritten constructor or a trap
    go e=case e of
      CLet y a b | returnsVar y b, Just (a',r)<-go a -> Just (CLet y a' b,r)
      -- a binding before the constructor runs before the store: it may read
      -- h by projection, never keep it
      CLet y a b | y/=h, readsOnly h 64 a, Just (b',r)<-go b -> Just (CLet y a b',r)
      CIf c a b | readsOnly h 64 c, Just (a',ra)<-go a, Just (b',rb)<-go b -> Just (CIf c a' b',ra || rb)
      CErr _ -> Just (e,False)
      CMk t v fs | t/=2, not (null fs), length fs<=64, all (readsOnly h (length fs)) fs,
        all (\x->not (mentions x e)) (names fs) ->
          Just (foldr (\(x,f) b->CLet x f b)
                  (CIf (CTagEq t v (CVar h))
                       (CApp (CApp (CVar "$reuse.fresh") (CVar h)) (CMk t v (map CVar (names fs))))
                       (CMk t v (map CVar (names fs))))
                  (zip (names fs) fs),True)
      _ -> Nothing
    names fs=["$elem."++h++"."++show i | i<-[0..length fs-1]]
    -- some read of a field of h in the element computation: h is a
    -- constructor, so the layout test may read its header
    projects n=case n of
      CProj _ (CVar y) -> y==h
      _ -> False
    returnsVar y (CVar z)=y==z
    returnsVar y (CLet k (CApp (CVar f) (CInt 0)) b)=f==entryTickName && k/=y && returnsVar y b
    returnsVar _ _=False
-- a freshly constructed (non-list) value: a constructor in every exit, seen
-- through lets that bind it and return it past fuel ticks
freshHead :: Core -> Bool
freshHead e=case e of
  CMk t _ fs -> t/=2 && not (null fs)
  CLet y a b | returnsVar b -> freshHead a
             | otherwise -> freshHead b
    where returnsVar (CVar z)=z==y
          returnsVar (CLet k (CApp (CVar f) (CInt 0)) r)=f==entryTickName && k/=y && returnsVar r
          returnsVar _=False
  CIf _ a b -> freshHead a && freshHead b
  CErr _ -> True
  CApp (CApp (CVar "$reuse.fresh") (CVar _)) c -> freshHead c
  _ -> False
-- Known constructors. A let whose value ends, through lets, in a
-- constructor, and whose variable is only tested (as an if's condition),
-- projected, or reused by $reuse.fresh, never reaches memory: its lets
-- float out in order, its fields get names of their own, its tests are
-- decided and its projections read the fields. Typed binders are unique,
-- so floating captures nothing. A callback inlined into a walker hands its
-- Option over this way (std/map's update: f (Some old), then a match).
knownCtors :: (Name -> Maybe (Int,Int)) -> Core -> Core
knownCtors nullaryCtor e=let e'=kcStep e in if e'==e then e else knownCtors nullaryCtor e'
  where
    kcStep x=case x of
      CLet o rhs body | Just (wrap,CMk tg v fs)<-peel rhs, inspected o tg body ->
        let fns=[o++".f"++show k | k<-[0..length fs-1]]
        in wrap (foldr (\(f,y) b->CLet f y b) (decide o tg v fns body) (zip fns fs))
      CLet k a b -> CLet k (kcStep a) (kcStep b)
      CApp f a -> CApp (kcStep f) (kcStep a)
      CIf c a b -> CIf (kcStep c) (kcStep a) (kcStep b)
      CMk t v fs -> CMk t v (map kcStep fs)
      CProj k a -> CProj k (kcStep a)
      CTagEq t v a -> CTagEq t v (kcStep a)
      _ -> x
    peel (CLet y a b) | Just ticks<-returnsTicks y b = do (w,c)<-peel a; Just (w . ticks,c)
    peel (CLet k a b)=do (w,c)<-peel b; Just (CLet k a . w,c)
    peel (CIf cond a (CErr m))=do (w,c)<-peel a; Just (\x->CIf cond (w x) (CErr m),c)
    peel (CIf cond (CErr m) b)=do (w,c)<-peel b; Just (\x->CIf cond (CErr m) (w x),c)
    peel c@(CMk _ _ _)=Just (id,c)
    peel (CVar g) | Just (tg,v)<-nullaryCtor g = Just (id,CMk tg v [])
    peel _=Nothing
    returnsTicks y (CVar z) | y==z = Just id
    returnsTicks y (CLet k (CApp (CVar f) (CInt 0)) b)
      | f==entryTickName && k/=y = fmap (CLet k (CApp (CVar f) (CInt 0)) .) (returnsTicks y b)
    returnsTicks _ _=Nothing
    inspected o tg x=case x of
      CVar y -> y/=o
      CIf (CTagEq t _ (CVar y)) a b | y==o -> t==tg && inspected o tg a && inspected o tg b
      CProj _ (CVar y) | y==o -> True
      CApp (CApp (CVar "$reuse.fresh") (CVar y)) m | y==o -> inspected o tg m
      CLam _ b -> not (mentions o b)
      _ -> all (inspected o tg) (children x)
    decide o tg v fns x=let d=decide o tg v fns in case x of
      CIf (CTagEq _ w (CVar y)) a b | y==o -> if w==v then d a else d b
      CProj k (CVar y) | y==o -> if k>=0 && k<length fns then CVar (fns!!k) else CErr "known constructor: no such field"
      CApp (CApp (CVar "$reuse.fresh") (CVar y)) m | y==o -> d m
      CLet k a b -> CLet k (d a) (d b)
      CApp f a -> CApp (d f) (d a)
      CIf c a b -> CIf (d c) (d a) (d b)
      CMk t w fs -> CMk t w (map d fs)
      CProj k a -> CProj k (d a)
      CTagEq t w a -> CTagEq t w (d a)
      _ -> x

occurrences :: String -> Core -> Int
occurrences x e=length [() | CVar y<-nodes e, y==x]

-- a call inlined: its parameters bound to the arguments in order, every
-- binder of the body renamed under the prefix
-- the map family's bodies from the linked program, and the functions its
-- empty maps name (their comparators), for Reuse's walkers
mapBodiesOf :: Prog -> Prog
mapBodiesOf linked=M.union roots (M.restrictKeys linked (named `S.union` stubs))
  where
    roots=M.filterWithKey (\name _ -> any (`isPrefixOf` name) (["balance@","node@","insGo@","altGo@","alter@","update@","insertWith@","rotRight@","rotLeft@","strings@","ints@","empty@"]++lookupRoots)) linked
    named0=S.fromList [g | (n,(_,b))<-M.toList roots, any (`isPrefixOf` n) ["strings@","ints@","empty@","altGo@"], CVar g<-nodes b, '@' `elem` g]
    -- and the helpers those call, two levels (Reuse expandCmp)
    refsOf ns=S.fromList [g | (_,(_,b))<-M.toList (M.restrictKeys linked ns), CVar g<-nodes b, '@' `elem` g]
    named=let n1=refsOf named0 in S.unions [named0,n1,refsOf n1]
    -- and the globals those name (the comparators' constructor stubs)
    stubs=S.fromList [c | (_,(_,b))<-M.toList (M.restrictKeys linked named), CVar c<-nodes b, Just ([],_)<-[M.lookup c linked]]

-- the lookups that get a version for a known comparator (Reuse lookupTwins)
-- and their walkers
lookupRoots :: [String]
lookupRoots=["get@","getGo@","getOr@","getOrGo@","member@","memberGo@"]

inlineCall :: String -> ([Name],Core) -> [Core] -> Core
inlineCall pre (ps,b) args=foldr (\(p,a) r->CLet (pre++p) a r) (renameBinders pre (M.fromList [(p,pre++p) | p<-ps]) b) (zip ps args)
-- a linked body's variable aliases (x = y), substituted away; typed
-- binders are unique, so nothing is captured
dropAliases :: M.Map Name Name -> Core -> Core
dropAliases env e=case e of
  CVar v -> CVar (M.findWithDefault v v env)
  CLet x (CVar v) b -> dropAliases (M.insert x (M.findWithDefault v v env) env) b
  CLet x a b -> CLet x (dropAliases env a) (dropAliases env b)
  CLam qs b -> CLam qs (dropAliases env b)
  CApp f a -> CApp (dropAliases env f) (dropAliases env a)
  CIf c a b -> CIf (dropAliases env c) (dropAliases env a) (dropAliases env b)
  CMk t v fs -> CMk t v (map (dropAliases env) fs)
  CTagEq t v a -> CTagEq t v (dropAliases env a)
  CProj k a -> CProj k (dropAliases env a)
  _ -> e

renameBinders :: String -> M.Map Name Name -> Core -> Core
renameBinders pre env e=case e of
  CVar v -> CVar (M.findWithDefault v v env)
  CLet x a b -> let x'=pre++x in CLet x' (renameBinders pre env a) (renameBinders pre (M.insert x x' env) b)
  CLam ps b -> let ps'=map (pre++) ps in CLam ps' (renameBinders pre (M.union (M.fromList (zip ps ps')) env) b)
  CApp f a -> CApp (renameBinders pre env f) (renameBinders pre env a)
  CIf c a b -> CIf (renameBinders pre env c) (renameBinders pre env a) (renameBinders pre env b)
  CMk t v fs -> CMk t v (map (renameBinders pre env) fs)
  CTagEq t v a -> CTagEq t v (renameBinders pre env a)
  CProj k a -> CProj k (renameBinders pre env a)
  _ -> e

-- ReceiveTurns' region loop names: the inner loop and its cold cycle
cycleOf :: Name -> Maybe Name
cycleOf n | "$loop.in." `isPrefixOf` n=Just ("$loop.cycle."++drop (length "$loop.in.") n)
cycleOf _=Nothing
cycleTwinName :: Bool -> Name -> Name
cycleTwinName em inner=spinePrefix em++"cycle."++inner
-- owned-map twins: a tree walker that rebuilds in place, the map loop's own
-- cold cycle
walkerTwin,mapCycleTwin :: Name -> Name
walkerTwin n="$worker.mapown.walk."++n
mapCycleTwin n="$worker.mapown.cycle."++n
-- the twin families: spine reuse, and spine plus element reuse (used only on
-- a list whose elements are fresh too)
spinePrefix :: Bool -> String
spinePrefix False="$worker.spine."
spinePrefix True="$worker.spineE."
-- runtime.c REGION_MUT_BIT: the region's loop overwrites its state in place
regionMutBit :: Integer
regionMutBit=2^(58::Int)
mutating :: Core -> Core
mutating=mutatingAt 0
-- with the written component of the packed state (runtime.c REGION_MUT_SHIFT)
mutatingAt :: Integer -> Core -> Core
mutatingAt comp seqValue=CApp (CApp (CVar "bor") seqValue) (CInt (regionMutBit+comp*2^(52::Int)))

-- a cons whose tail is Nil, after any lets that compute its head
freshCell :: Core -> Bool
freshCell (CLet _ _ rest)=freshCell rest
freshCell (CMk 2 1 [_,t])=t==CMk 2 0 [] || t==CVar "Nil"
freshCell _=False

seededBuilders :: S.Set Name -> Prog -> M.Map Name (Int,Int)
seededBuilders resetting definitions=M.mapMaybeWithKey summarize definitions
  where
    summarize n fn@(ps,_) = fmap ((,) (length ps)) (builderSlot n fn)
    -- A builder returns its private accumulator, or tail-calls itself
    -- with one new cons. No guard, payload or other argument sees the
    -- accumulator. Its output is private exactly when its seed is private.
    builderSlot name (ps,body)
      | name `elem` ps || null ps || not (bounded 256 body) = Nothing
      | otherwise = case [i | (i,p)<-zip [0..] ps,
                               Just True<-[ends i p (S.fromList ps) normalized]] of
          [i]->Just i
          _->Nothing
      where
        normalized=normIn (S.fromList ps) body
        safe p scope e=not (mentions p e || resets resetting scope e)
        ends i p scope (CLet k rhs rest)
          | k/=p && k/=name && safe p scope rhs=ends i p (S.insert k scope) rest
        ends i p scope (CIf c a b) | safe p scope c=(||) <$> ends i p scope a <*> ends i p scope b
        ends _ p _ (CVar k) | k==p=Just False
        ends i p scope expr=case spine expr of
          (CVar f,args) | f==name, length args==length ps,
            all (safe p scope) (take i args++drop (i+1) args),
            extends p scope (args!!i) -> Just True
          _ -> Nothing
        extends p scope (CLet k rhs rest) | k/=p && safe p scope rhs=extends p (S.insert k scope) rest
        extends p scope expr | Just (x,CVar t)<-consFields definitions scope expr=t==p && safe p scope x
        extends _ _ _=False

consFields _ _ (CMk 2 1 [x,t])=Just (x,t)
consFields definitions scope expr=case spine expr of
  (CVar f,[x,t]) | S.notMember f scope,
    Just ([h,r],CMk 2 1 [CVar a,CVar b])<-M.lookup f definitions,
    h==a && r==b -> Just (x,t)
  _ -> Nothing

-- A recursive backedge can carry the same private allocation into the
-- next activation. Candidate discovery alone grants no ownership: the
-- caller must supply a fresh root and every exit is checked above.

-- Does evaluating e call something that may reset the pool?
resets :: S.Set String -> S.Set String -> Core -> Bool
resets resetting bound e=case e of
  CVar f->f `S.member` resetting
  CLet x rhs body->resets resetting bound rhs || resets resetting (S.insert x bound) body
  CApp {}->let (head',args)=spine e
               dynamic=case head' of CVar f->f `S.member` bound;_->True
           in dynamic || any (resets resetting bound) (head':args)
  CLam _ _->False -- constructing a closure does not execute its body
  _->any (resets resetting bound) (children e)

-- Only constructor-producing exits establish freshness. Error exits do not
-- return. The bounded search rejects differing branch shapes and bare aliases.
resultShape :: Core -> Maybe Shape
resultShape e | not (bounded 256 e) = Nothing
resultShape e = case shapes e of
  Just ss | [s@(t,v,n)]<-S.toList ss, n>0, n<=64 -> Just (t,v,n)
  _ -> Nothing
  where
    shapes (CMk t v fs) = Just (S.singleton (t,v,length fs))
    shapes (CLet _ _ b) = shapes b
    shapes (CIf _ a b) = S.union <$> shapes a <*> shapes b
    shapes (CErr _) = Just S.empty
    shapes _ = Nothing
width :: Shape -> Int
width (_,_,n)=n

-- Canonicalize aliases of this root only. The root is not rebound anywhere in
-- its scope; alias substitutions respect lexical shadowing. This includes
-- separate branch scopes, without claiming that arbitrary joins are unique.
aliases :: String -> Core -> Maybe Core
aliases x b | rebinds x b = Nothing
aliases x b = Just (go S.empty b)
  where
    go env e = case e of
      CVar y | S.member y env -> CVar x
      CLet y a rest ->
        let a'=go env a; env'=S.delete y env
        in if a'==CVar x then go (S.insert y env') rest
           else CLet y a' (go env' rest)
      CIf c a d -> CIf (go env c) (go env a) (go env d)
      CApp a d -> CApp (go env a) (go env d)
      CMk t v fs -> CMk t v (map (go env) fs)
      CProj k a -> CProj k (go env a)
      CTagEq t v a -> CTagEq t v (go env a)
      CLam ps a -> CLam ps (go (foldr S.delete env ps) a)
      _ -> e

-- Children may escape: a freshly allocated parent cannot be reachable from
-- its pre-existing children. Whole-parent uses and captures are rejected.
readsOnly :: String -> Int -> Core -> Bool
readsOnly x n = go
  where
    go (CVar y) = x/=y
    go (CProj k (CVar y)) | x==y = k>=0 && k<n
    go (CTagEq _ _ (CVar y)) | x==y = True
    go (CLet y a b) = x/=y && go a && go b
    go (CLam ps b) = x `notElem` ps && not (mentions x b)
    go e = all go (children e)
mentions :: String -> Core -> Bool
mentions x (CVar y) = x==y
mentions x e = any (mentions x) (children e)
rebinds :: String -> Core -> Bool
rebinds x (CLet y a b) = x==y || rebinds x a || rebinds x b
rebinds x (CLam ps b) = x `elem` ps || rebinds x b
rebinds x e = any (rebinds x) (children e)
spine :: Core -> (Core,[Core])
spine = go [] where go xs (CApp f a)=go (a:xs) f; go xs f=(f,xs)
bounded :: Int -> Core -> Bool
bounded n e = length (take (n+1) (nodes e))<=n
nodes :: Core -> [Core]
nodes e=e:concatMap nodes (children e)
children :: Core -> [Core]
children (CApp a b) = [a,b]
children (CLet _ a b) = [a,b]
children (CIf c a b) = [c,a,b]
children (CMk _ _ fs) = fs
children (CProj _ a) = [a]
children (CTagEq _ _ a) = [a]
children (CLam _ b) = [b]
children _ = []
