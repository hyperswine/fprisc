-- Intent: a callback's body as a record kernel wants it: `mapBody`,
-- `predicateBody` and `foldBody`, one for each kind of callback. Small helpers
-- are copied in and products taken apart, so that every field of a row is
-- arithmetic over the row's columns. What the callback works out once has one
-- local in the result, so neither the kernel nor the time to compile it doubles
-- from line to line.
module Core.Opt.Vector.Body
  (Helpers, helpersOf, mapBody, predicateBody, foldBody, small, discardable, canFail, knownBool) where

import Control.Monad (guard,join)
import Control.Monad.State.Strict (State,evalState,state)
import Core.Analysis
import Core.LoweringPlan (TE(..),Key(KFact),keyName,planSpine,planOccurs,samePlan,traversePlanChildren,foldPlanChildren)
import Core.Syntax
import Data.Functor.Identity (Identity(..))
import qualified Data.Map.Lazy as ML
import qualified Data.Map.Strict as M

mapBody :: Helpers -> Name -> TE -> TE
mapBody helpers owner = takeApartProducts (program helpers) . copyHelpers helperDepth Nothing helpers owner

predicateBody :: Helpers -> Name -> Key -> TE -> TE
predicateBody helpers owner row = copyHelpers helperDepth (Just row) helpers owner

-- a fold's helpers stay calls: only second names go
foldBody :: Helpers -> Name -> TE -> TE
foldBody = copyHelpers 0 Nothing

-- ---- helpers -----------------------------------------------------------------

-- The top-level functions a callback can call. `copySize d h` is how many nodes
-- a call to h leaves behind when its own helpers are copied in too, d levels
-- deep; it stops counting past copyLimit.
data Helpers = Helpers { program :: Prog, definition :: Name -> Maybe ([Key],TE), copySize :: Int -> Name -> Int }

helpersOf :: Prog -> M.Map Name (Maybe ([Key],TE)) -> Helpers
helpersOf prog defs = Helpers prog find size
  where
    find h = join (M.lookup h defs)
    -- lazy: a plan asks for few names, and most programs have no record map
    sizes = ML.map (fmap (\(_,body) -> [total depth body | depth <- [0..helperDepth]])) defs
    size depth h = case join (M.lookup h sizes) of
      Just known | depth >= 0 -> known !! depth
      _ -> 0
    total depth body = foldr (\h n -> min (copyLimit+1) (n + size (depth-1) h)) (min (copyLimit+1) (nodes body)) (calls body)
    calls e = [h | Just (h,_,_,_) <- [saturated find e]] ++ foldPlanChildren (\x rest -> calls x ++ rest) [] e

-- How many levels of helpers are copied in, and how much one call may become. A
-- larger helper stays a call: the kernel makes that call when the helper
-- computes with plain numbers, and there is no kernel when it does not. Without
-- the limit a helper of ten calls, each to one of ten calls, was copied millions
-- of times: a JSON codec in the callback used up the compiler's memory.
helperDepth, copyLimit :: Int
helperDepth = 8
copyLimit = 2000

-- may this be copied for the sake of a kernel?
small :: TE -> Bool
small e = nodes e <= copyLimit

saturated :: (Name -> Maybe ([Key],TE)) -> TE -> Maybe (Name,[Key],TE,[TE])
saturated find e = case planSpine e [] of
  (PGlobal h,args@(_:_)) | Just (ps,body) <- find h, length ps == length args -> Just (h,ps,body,args)
  _ -> Nothing

-- Map fields expand saturated helpers inside constructors. Predicates only
-- expand calls that would otherwise take the whole row. An argument that is
-- more than a name or a literal gets a local, worked out before the body as the
-- call does. Every local of the result has a name of its own, so what is put
-- under a binder later is never captured, and a second name for the row is the
-- row itself: a helper that takes it whole does not make it escape.
copyHelpers :: Int -> Maybe Key -> Helpers -> Name -> TE -> TE
copyHelpers levels predicateRow helpers owner start = evalState (copy levels M.empty start) 0
  where
    copy :: Int -> M.Map Key TE -> TE -> State Int TE
    copy depth env e = case e of
      PRef k -> pure (M.findWithDefault e k env)
      PLet k a b -> do
        value <- copy depth env a
        bound k value (\named -> copy depth (M.insert k named env) b)
      PLam ks b -> do
        names <- traverse own ks
        PLam names <$> copy depth (M.fromList (zip ks (map PRef names)) <> env) b
      PMk {} | Just _ <- predicateRow -> below 0
      _ | depth > 0, Just (h,ps,body,args) <- saturated (definition helpers) e, h /= owner, copySize helpers (depth-1) h <= copyLimit -> do
            values <- traverse (copy depth env) args
            if maybe True (\row -> any (planOccurs row) values) predicateRow
              then given (zip ps values) M.empty (\inner -> copy (depth-1) inner body)
              else below depth
        | otherwise -> below depth
      where below d = traversePlanChildren (const (copy d env)) e
    given [] env rest = rest env
    given ((p,value):more) env rest = bound p value (\named -> given more (M.insert p named env) rest)
    bound k value rest
      | atomic value = rest value
      | otherwise = own k >>= \name -> PLet name value <$> rest (PRef name)
    own k = state (\n -> (KFact (keyName k ++ "$" ++ show n),n+1))

-- ---- products ----------------------------------------------------------------

-- A helper that answers a tuple, taken apart at once: `(x, vx) = bounce p v`
-- is a let of the inlined `if .. then (a, b) else (c, d)`, a tag test on
-- it and a projection per name. The per-field duals need the field's own
-- arithmetic, so projections and tag tests move into the branches until they
-- meet the construction: `proj 0 (if c then (a, b) else (c', d))` is
-- `if c then a else c'`, a tuple's tag test is True. An `if` on a known
-- Bool, or whose arms are equal, is its arm. Only what the duals compute
-- changes shape: each field keeps the operations, in order, that it had.
-- (sim's `move`, docs/2026-11-18-RECORD-VECTORS-AND-SORT.md.)
-- A number keeps its local. A product is put where it is used, and its test and
-- its parts get locals first, so using it often repeats no work.
takeApartProducts :: Prog -> TE -> TE
takeApartProducts prog = go M.empty
  where
    go env e = case e of
      PRef k -> M.findWithDefault e k env
      PLet x a b -> bind env x (go env a) b
      PProj k x -> proj k (go env x)
      PTag t v x -> tagEq t v (go env x)
      PIf c a b -> iff (go env c) (go env a) (go env b)
      _ -> mapChildren (go env) e

    -- `x = value; body`, with the value already taken apart
    bind env x value body = case value of
      _ | atomic value -> known value
      -- its own locals first: they are worked out before it either way
      PLet y v inner | product' value -> PLet y v (bind env x inner body)
      PMk t v fs | not (null fs) -> inParts t v fs
      PIf c a b | Just (t,v,n) <- shapeOf value ->
        if atomic c then inParts t v [proj i value | i <- [0..n-1]]
        else PLet test c (bind env x (PIf (PRef test) a b) body)
      -- arms of different shapes: a small value goes to each of its uses
      _ | product' value, demands x body || discardable prog value, uses body * nodes value <= copyLimit -> known value
        | otherwise -> keep x value (go env body)
      where
        known v = go (M.insert x v env) body
        inParts t v fs =
          let numbered = [(KFact (keyName x ++ "." ++ show i),f) | (i,f) <- zip [0 :: Int ..] fs]
              parts = [if atomic f then f else PRef k | (k,f) <- numbered]
          in foldr (\(k,f) rest -> if atomic f then rest else keep k f rest) (known (PMk t v parts)) numbered
        test = KFact (keyName x ++ ".if")
        uses e = (if e == PRef x then 1 else 0) + foldPlanChildren (\y n -> uses y + n) (0 :: Int) e
    keep x value body
      | discardable prog value, not (planOccurs x body) = body
      | otherwise = PLet x value body

    iff c a b
      | c == PBool True = a
      | c == PBool False = b
      | discardable prog c, samePlan a b = a
      | otherwise = PIf c a b
    proj k x = case x of
      PMk _ _ fs | k >= 0 && k < length fs -> fs !! k
      PIf c a b -> iff c (proj k a) (proj k b)
      PLet y v b -> keep y v (proj k b)
      PErr _ -> x
      _ -> PProj k x
    tagEq t v x = case x of
      PMk t' v' fs | t' /= 1 || not (null fs) -> PBool (t == t' && v == v')
      PIf c a b -> iff c (tagEq t v a) (tagEq t v b)
      PLet y w b -> keep y w (tagEq t v b)
      PErr _ -> x
      _ -> PTag t v x

-- does this answer something built here, that can be taken apart?
product' :: TE -> Bool
product' value = case value of
  PMk _ _ fs -> not (null fs)
  PIf _ a b -> product' a || product' b
  PLet _ _ b -> product' b
  _ -> False

-- the one construction every arm makes
shapeOf :: TE -> Maybe (Int,Int,Int)
shapeOf value = case value of
  PMk t v fs | not (null fs) -> Just (t,v,length fs)
  PLet _ _ b -> shapeOf b
  PIf _ (PErr _) b -> shapeOf b
  PIf _ a (PErr _) -> shapeOf a
  PIf _ a b -> do
    one <- shapeOf a
    guard (shapeOf b == Just one)
    pure one
  _ -> Nothing

-- ---- questions about an expression -------------------------------------------

atomic :: TE -> Bool
atomic e = case e of PRef _ -> True; PInt _ -> True; PBool _ -> True; _ -> False

nodes :: TE -> Int
nodes e = 1 + foldPlanChildren (\x rest -> nodes x + rest) 0 e

-- A known Boolean result can still require strict work to produce.
knownBool :: TE -> Maybe Bool
knownBool (PBool b) = Just b
knownBool (PIf _ yes no) = do
  b <- knownBool yes
  guard (knownBool no == Just b)
  pure b
knownBool _ = Nothing

-- Inlining a strict initializer into just one arm would make its effects
-- conditional. A use in the test, or in both arms, remains strict.
demands :: Key -> TE -> Bool
demands key e = case e of
  PRef k -> k == key
  PIf c t f -> needs c || case knownBool c of
    Just b -> needs (if b then t else f)
    Nothing -> needs t && needs f
  PLet k a b -> needs a || (k /= key && needs b)
  PLam {} -> False
  _ -> foldPlanChildren (\x rest -> needs x || rest) False e
  where needs = demands key

-- Simplifying a dead let or an equal-arm branch discards strict work.
-- Calls to program definitions (even ones named like primitives) and
-- arithmetic that can trap must still execute.
discardable :: Prog -> TE -> Bool
discardable prog = only prog trapFreePrimitives

-- Can working this out end the actor for a reason of the program's own? A row
-- must fail where the callback does, so such work stays before what follows it.
canFail :: Prog -> TE -> Bool
canFail prog = not . only prog safePrimitives

only :: Prog -> [String] -> TE -> Bool
only prog primitives e = case e of
  PRef _ -> True
  PBool _ -> True
  PInt _ -> True
  PStr _ -> True
  PEqInt x _ -> quiet x
  PTag _ _ x -> quiet x
  PProj _ x -> quiet x
  PLet _ a b -> quiet a && quiet b
  PMk _ _ fs -> all quiet fs
  PIf c t f -> all quiet [c,t,f]
  _ -> case planSpine e [] of
    (PGlobal h,args@(_:_)) -> M.notMember h prog && h `elem` primitives &&
      safePrimitiveArity h == Just (length args) && all quiet args
    _ -> False
  where quiet = only prog primitives

mapChildren :: (TE -> TE) -> TE -> TE
mapChildren f = runIdentity . traversePlanChildren (const (Identity . f))
