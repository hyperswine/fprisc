-- Verify scalar and projected callback bodies under their declared raw-word
-- ABI. Unification variables are local proof obligations for expressions
-- and reachable helpers. No inferred signature leaves this module.
--
-- Cross-reference: AOT raw-word specialization uses `Kind` (KI/KD/KS/KB:
-- raw Int, F64, F32, boxed), whereas Sol's JIT uses `Sol.JitCore.JTy`
-- (JB/JI/JD/JW/JT: bottom, exact i64, inexact f64, ambiguous numeric, Bool).
-- They are intentionally separate lattices; see `sol-vm/Sol/JitCore.hs`.
module KernelKinds (Bodies, verifyProjected, verifyProjectedComponent, usesPrimitive) where
import Core.LoweringPlan (TE(..),keyName)
import Compiler.DataLayout (Kind(..))
import Control.Monad.State.Strict
import Control.Monad (guard, zipWithM_)
import Core.Primitives (entryTickName)
import qualified Data.Map.Strict as M

data Term = Var Int | Known Kind deriving (Eq)
data Solve = Solve Int (M.Map Int Term) (M.Map String ([Term],Term))
type K = StateT Solve Maybe
fresh :: K Term
fresh = do Solve n s fs <- get; put (Solve (n+1) s fs); pure (Var n)
resolve :: Term -> K Term
resolve t@(Known _) = pure t
resolve t@(Var n) = do Solve _ s _ <- get; maybe (pure t) resolve (M.lookup n s)
unify :: Term -> Term -> K ()
unify a b = do
  x <- resolve a; y <- resolve b
  case (x,y) of
    _ | x == y -> pure ()
    (Var n,t) -> modify (\(Solve i s fs) -> Solve i (M.insert n t s) fs)
    (t,Var n) -> unify (Var n) t
    _ -> lift Nothing
type Bodies = M.Map String (Maybe ([String],TE))

function :: Bodies -> String -> K ([Term],Term)
function prog f = do
  Solve _ _ fs <- get
  case M.lookup f fs of
    Just sig -> pure sig
    Nothing -> do
      (ps,b) <- lift (M.lookup f prog >>= id)
      args <- mapM (const fresh) ps; result <- fresh
      modify (\(Solve i s tab) -> Solve i s (M.insert f (args,result) tab))
      actual <- expr prog (M.fromList (zip ps args)) b
      unify result actual
      pure (args,result)
usesPrimitive :: [String] -> TE -> Bool
usesPrimitive prims = go
  where
    go e = case e of
      PApp h args@(_:_) -> h `elem` prims || any go args
      PRef k -> keyName k `elem` prims
      PIf c a b -> go c || go a || go b
      PLet _ a b -> go a || go b
      PEqInt x _ -> go x
      PTag 1 _ x -> go x
      _ -> False

expr :: Bodies -> M.Map String Term -> TE -> K Term
expr prog env e = case e of
  PApp h args@(_:_) | M.notMember h env -> application h args
  PRef k -> lift (M.lookup (keyName k) env)
  PInt _ -> pure (Known KI)
  PBool _ -> pure (Known KB)
  PMk 1 _ [] -> pure (Known KB)
  PEqInt x _ -> do t <- check x; unify t (Known KI); pure (Known KB)
  PTag 1 _ x -> do t <- check x; unify t (Known KB); pure (Known KB)
  PLet k a b -> do t <- check a; expr prog (M.insert (keyName k) t env) b
  PIf c a b -> do
    t <- check c; unify t (Known KB)
    x <- check a; y <- check b; unify x y; pure x
  PErr _ -> fresh
  _ -> lift Nothing
  where
    check = expr prog env
    literal x = case x of PInt _ -> True; _ -> False
    application h args
      | M.member h prog = do
          (ps,r) <- function prog h
          guard (length ps == length args)
          xs <- mapM check args; zipWithM_ unify ps xs; pure r
      | h=="f64frombits", [hi,lo]<-args, all literal [hi,lo] = pure (Known KD)
      | h=="f32frombits", [bits]<-args, literal bits = pure (Known KS)
      | h==entryTickName, [tick]<-args, literal tick = pure (Known KI)
      | [a,b]<-args, Just (input,output)<-primitive h = do
          x <- check a; y <- check b
          if h `elem` ["==","!="] then unify x y else unify x (Known input) >> unify y (Known input)
          pure (Known output)
      | otherwise = lift Nothing
primitive :: String -> Maybe (Kind,Kind)
primitive op = do
  (k,o) <- case splitAt 4 op of
    ("F64.",o) -> Just (KD,o)
    ("F32.",o) -> Just (KS,o)
    _ -> Just (KI,op)
  guard (o `elem` ["+","-","*","/","==","!=","<",">","<=",">="])
  pure (k,if o `elem` ["+","-","*","/"] then k else KB)
verifyProjected :: Bodies -> [String] -> ([Kind],Kind) -> TE -> Bool
verifyProjected prog ps sig body =
  maybe False (const True) (evalStateT (checkBody prog ps sig body) (Solve 0 M.empty M.empty))

checkBody :: Bodies -> [String] -> ([Kind],Kind) -> TE -> K ()
checkBody prog ps (ks,r) body = do
  guard (length ps == length ks)
  actual <- expr prog (M.fromList (zip ps (map Known ks))) body
  unify actual (Known r)

-- Fix the requested signatures before checking their bodies and reachable helpers.
verifyProjectedComponent :: Bodies -> M.Map String ([Kind],Kind) -> Bool
verifyProjectedComponent prog sigs = maybe False (const True) (evalStateT check (Solve 0 M.empty known))
  where
    known = M.map (\(args,result) -> (map Known args,Known result)) sigs
    check = mapM_ member (M.toList sigs)
    member (f,sig) = do
      (ps,b) <- lift (M.lookup f prog >>= id)
      checkBody prog ps sig b
