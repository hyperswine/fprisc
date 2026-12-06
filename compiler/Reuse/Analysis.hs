-- Which functions may reset the pool, on erased Core: the fact typed reuse
-- is given (Core.Typed.Reuse, Compiler.Native.Linked). The erased reuse
-- passes this module served are gone.
module Reuse.Analysis (poolResetters,poolResettersWith) where

import Core.Syntax (Core(..), Prog, packName)
import Core.Primitives (primArities, entryTickName)
import Core.Region.Syntax (Hook(..), hookName)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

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

spine :: Core -> (Core,[Core])
spine = go [] where go xs (CApp f a)=go (a:xs) f; go xs f=(f,xs)

children :: Core -> [Core]
children (CApp a b) = [a,b]
children (CLet _ a b) = [a,b]
children (CIf c a b) = [c,a,b]
children (CMk _ _ fs) = fs
children (CProj _ a) = [a]
children (CTagEq _ _ a) = [a]
children (CLam _ b) = [b]
children _ = []
