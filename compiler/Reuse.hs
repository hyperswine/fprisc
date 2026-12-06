-- Bounded uniqueness proofs for fresh constructors and private consuming entries.
-- Public calls remain borrowing. Only a fresh, nonescaping root can transfer
-- ownership; last syntactic use of a borrowed value is never sufficient.
--
-- Submodules:
--   * Reuse.Analysis  — Core AST reset/alias/shape analysis and builder summaries
--   * Reuse.ListSpine — consuming list-spine, owned-map, and lookup workers
module Reuse
  ( reuseFresh,
    reuseProgram,
    reuseProgramWithImports,
    spineBuilders,
    reuseView,
    poolResetters,
    mapBodiesOf
  ) where

import Control.Applicative ((<|>))
import Core.Syntax (Core(..), Prog, Name)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.List (isPrefixOf)
import Data.Maybe (mapMaybe, fromMaybe)
import Reuse.Analysis
import Reuse.ListSpine (consumeListSpines)

reuseFresh :: Core -> Core
reuseFresh body = rewrite (poolResetters (M.singleton "$reuse.entry" ([],body))) M.empty S.empty body


-- Each clone consumes one parameter and returns that same allocation (or
-- fails). Other parameters remain borrowing. No wrapper, descriptor or exported
-- ABI is changed. Bodies and call sites are in the same compilation unit.
reuseProgram :: S.Set String -> S.Set String -> Prog -> (Prog,[String])
reuseProgram = reuseProgramWithImports M.empty M.empty M.empty

reuseProgramWithImports :: M.Map Name (Int,Int) -> Prog -> Prog -> S.Set String -> S.Set String -> Prog -> (Prog,[String])
reuseProgramWithImports linked mapBodies imports resetting excluded prog = (spineProgram `M.union` additions,
  ["# private consuming workers: "++show (M.size additions),
   "# private consuming list traversals: "++show (M.size spineProgram - M.size rewritten)])
  where
    spineProgram = consumeListSpines linked mapBodies (prog `M.union` imports) resetting excluded rewritten
    choose (name,(ps,b))
      | "$worker." `isPrefixOf` name || S.member name excluded ||
        null ps || length ps>64 || not (bounded 256 b) = Nothing
      | otherwise = case mapMaybe (candidate name ps b) (zip [0..] ps) of
          p:_ -> Just (name,p)
          _ -> Nothing
    candidate name ps b (i,p) = do
      b' <- aliases p b
      shape <- resultShape b' <|> recursiveShape name i b'
      -- Do not assume calls, closures or other parameters are disjoint from
      -- a borrowed input. The caller establishes disjointness for the clone.
      let worker="$worker.consume."++show i++"."++name
      -- made on the checked code already (Core.Typed.Reuse)
      if M.member worker prog then Nothing else pure ()
      _ <- consumingBody name ps i shape worker b'
      pure (i,shape,length ps,worker)
    consumingBody name ps i shape worker = go
      where
        root=ps!!i
        scope=S.fromList ps
        safe a=readsOnly root (width shape) a && not (resets resetting scope a)
        go (CIf c yes no) | safe c = CIf c <$> go yes <*> go no
        go expr | (CVar f,args)<-spine expr, f==name, f `S.notMember` scope,
                  length args==length ps, all safe args,
                  all (not . mentions root) (drop (i+1) args),
                  CMk t v fields<-args!!i, (t,v,length fields)==shape =
          let updated=CApp (CApp (CVar "$reuse.fresh") (CVar root)) (args!!i)
          in Just (foldl CApp (CVar worker) (take i args++[updated]++drop (i+1) args))
        go expr=consume resetting M.empty scope root shape expr
    plans = M.fromList (take 128 (mapMaybe choose (M.toAscList prog)))
    -- A return twin made on typed Core (`$worker.retN.f`, a join point's
    -- included) answers its result in registers: a product built there is
    -- no cell to write over a dead one, and the typed lowering that emits
    -- the twin has no store for it. The typed pass leaves twins alone for
    -- the same reason (Core.Typed.Reuse).
    rewritten = M.mapWithKey (\name (ps,b)->if "$worker.ret" `isPrefixOf` name then (ps,b)
                                            else (ps,rewrite resetting plans (S.fromList ps) b)) prog
    used = S.fromList [f | (_,(_,b))<-M.toList rewritten, e<-nodes b,
                          (CVar f,_)<-[spine e], "$worker.consume." `isPrefixOf` f]
    additions = M.fromList [(worker,(ps,out)) |
      (name,(i,shape,_,worker))<-M.toList plans, S.member worker used,
      let (ps,b)=prog M.! name,
      Just b'<-[aliases (ps!!i) b],
      Just out<-[consumingBody name ps i shape worker b']]


recursiveShape :: String -> Int -> Core -> Maybe Shape
recursiveShape name slot expr = case S.toList shapes of
  [shape@(_,_,n)] | n>0 && n<=64 -> Just shape
  _ -> Nothing
  where
    shapes=S.fromList [(t,v,length fs) | node<-nodes expr,
      (CVar f,args)<-[spine node], f==name, CMk t v fs:_<- [drop slot args]]

rewrite :: S.Set String -> Plans -> S.Set String -> Core -> Core
rewrite resetting plans = go
  where
    go locals e = case e of
      CLet x a b ->
        let a'=go locals a; scope=S.insert x locals; b'=go scope b
        in CLet x a' $ case resultShape a' of
          Just shape -> tryRoot resetting plans scope x shape b'
          _ -> b'
      CIf a b c -> CIf (go locals a) (go locals b) (go locals c)
      CApp a b -> CApp (go locals a) (go locals b)
      CMk t v fs -> CMk t v (map (go locals) fs)
      CProj k a -> CProj k (go locals a)
      CTagEq t v a -> CTagEq t v (go locals a)
      -- Never move a uniqueness proof into a closure.
      _ -> e

tryRoot :: S.Set String -> Plans -> S.Set String -> String -> Shape -> Core -> Core
tryRoot resetting plans locals x shape b = fromMaybe b $ do
  if bounded 256 b then pure () else Nothing
  b' <- aliases x b
  useRoot resetting plans locals x shape b'

-- Every successful path returns the original allocation, directly or through a
-- proven consuming callee. A non-tail transfer is allowed only if no old alias
-- survives into its continuation; its result becomes the next unique root.
consume :: S.Set String -> Plans -> S.Set String -> String -> Shape -> Core -> Maybe Core
consume resetting plans locals x shape e = case e of
  CMk t v fs | shape==(t,v,length fs), all ro fs ->
    Just (CApp (CApp (CVar "$reuse.fresh") (CVar x)) e)
  CVar y | x==y -> Just e
  CLet y a b | y/=x ->
    if ro a then CLet y a <$> consume resetting plans (S.insert y locals) x shape b
    else if not (mentions x b) then do
      a' <- consume resetting plans locals x shape a
      b' <- aliases y b
      CLet y a' <$> consume resetting plans (S.insert y locals) y shape b'

    else Nothing
  CIf c a b | ro c -> CIf c <$> consume resetting plans locals x shape a <*> consume resetting plans locals x shape b
  CErr _ -> Just e
  _ -> case spine e of
    (CVar f,args) | S.notMember f locals,
      Just (i,s,arity,worker)<-M.lookup f plans, s==shape, length args==arity,
      args!!i==CVar x, and [ro a | (j,a)<-zip [0..] args,j/=i] ->
        Just (foldl CApp (CVar worker) args)
    _ -> Nothing
  where ro e' = readsOnly x (width shape) e' && not (resets resetting locals e')

-- A last-use transfer may feed an arbitrary continuation, but that does not
-- prove that the entire expression returns the unique root. Keep this separate
-- from consume, whose return-shape guarantee permits subsequent transfers.
useRoot :: S.Set String -> Plans -> S.Set String -> String -> Shape -> Core -> Maybe Core
useRoot resetting plans locals x shape e = case consume resetting plans locals x shape e of
  Just out -> Just out
  Nothing -> case e of
    CLet y a b | y/=x ->
      if ro a then CLet y a <$> useRoot resetting plans (S.insert y locals) x shape b
      else if not (mentions x b) then do
        a' <- consume resetting plans locals x shape a
        pure (CLet y a' (tryRoot resetting plans (S.insert y locals) y shape b))
      else Nothing
    CIf c a b | ro c -> CIf c <$> useRoot resetting plans locals x shape a <*> useRoot resetting plans locals x shape b
    _ | ro e -> Just e
    _ -> Nothing
  where ro e' = readsOnly x (width shape) e' && not (resets resetting locals e')

