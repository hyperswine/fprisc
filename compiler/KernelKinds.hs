-- Verify scalar and projected callback bodies under their declared raw-word
-- ABI. Unification variables are local proof obligations for expressions
-- and reachable helpers. No inferred signature leaves this module.
--
-- Cross-reference: AOT raw-word specialization uses `Kind` (KI/KD/KS/KB:
-- raw Int, F64, F32, boxed), whereas Sol's JIT uses `Sol.JitCore.JTy`
-- (JB/JI/JD/JW: bottom, exact i64, inexact f64, ambiguous numeric). They are
-- intentionally separate lattices; see `compiler/Sol/JitCore.hs`.
module KernelKinds (Bodies, verifyProjected, verifyProjectedComponent, verifyComponent, usesPrimitive) where
import Core.Syntax (Core(..), Prog, spineOf)
import Core.LoweringPlan (TE(..),keyName)
import Compiler.DataLayout (Kind(..))
import Control.Monad.State.Strict
import Control.Monad (guard, zipWithM_)
import Core.Primitives (entryTickName)
import qualified Data.Map.Lazy as ML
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
type Bodies e = M.Map String (Maybe ([String],e))

function :: ScalarBody e => Bodies e -> String -> K ([Term],Term)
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
-- Inspect one node without converting a projected kernel back into Core.
-- Only the scalar subset produced by callback projection has a raw ABI.
data Scalar e = Local String | IntegerValue | BooleanValue | TestBoolean e
              | Apply String [e] | Bind String e e | Branch e e e | Trap | Unsupported
class ScalarBody e where
  scalar :: e -> Scalar e

instance ScalarBody Core where
  scalar e = case spineOf e of
    (CVar name,args@(_:_)) -> Apply name args
    _ -> case e of
      CVar n -> Local n
      CInt _ -> IntegerValue
      CMk 1 _ [] -> BooleanValue
      CTagEq 1 _ x -> TestBoolean x
      CLet n a b -> Bind n a b
      CIf c a b -> Branch c a b
      CErr _ -> Trap
      _ -> Unsupported

instance ScalarBody TE where
  scalar e = case e of
    PRef k -> Local (keyName k)
    PApp name args@(_:_) -> Apply name args
    PInt _ -> IntegerValue
    PBool _ -> BooleanValue
    PMk 1 _ [] -> BooleanValue
    PTag 1 _ x -> TestBoolean x
    PLet k a b -> Bind (keyName k) a b
    PIf c a b -> Branch c a b
    PErr _ -> Trap
    _ -> Unsupported

usesPrimitive :: ScalarBody e => [String] -> e -> Bool
usesPrimitive prims = go
  where
    go e = case scalar e of
      Apply h args -> h `elem` prims || any go args
      Local h -> h `elem` prims
      Branch c a b -> go c || go a || go b
      Bind _ a b -> go a || go b
      TestBoolean a -> go a
      _ -> False

expr :: (ScalarBody e,ScalarBody body) => Bodies body -> M.Map String Term -> e -> K Term
expr prog env e = case scalar e of
  Apply h args | M.notMember h env -> application h args
  Local n -> lift (M.lookup n env)
  IntegerValue -> pure (Known KI)
  BooleanValue -> pure (Known KB)
  TestBoolean x -> do t <- check x; unify t (Known KB); pure (Known KB)
  Bind n a b -> do t <- check a; expr prog (M.insert n t env) b
  Branch c a b -> do
    t <- check c; unify t (Known KB)
    x <- check a; y <- check b; unify x y; pure x
  Trap -> fresh
  _ -> lift Nothing
  where
    check = expr prog env
    literal x = case scalar x of IntegerValue -> True; _ -> False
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
verifyProjected :: Bodies TE -> [String] -> ([Kind],Kind) -> TE -> Bool
verifyProjected prog ps sig body =
  maybe False (const True) (evalStateT (checkBody prog ps sig body) (Solve 0 M.empty M.empty))

checkBody :: (ScalarBody e,ScalarBody body) => Bodies body -> [String] -> ([Kind],Kind) -> e -> K ()
checkBody prog ps (ks,r) body = do
  guard (length ps == length ks)
  actual <- expr prog (M.fromList (zip ps (map Known ks))) body
  unify actual (Known r)

-- Check given signatures for one component instead of inferring them: every
-- member body must type under its own signature, with callees inside the
-- component and imports fixed. A position the body never constrains (a
-- parameter only passed along) is accepted, which inference cannot do.
verifyComponent :: Prog -> M.Map String ([Kind],Kind) -> M.Map String ([Kind],Kind) -> Bool
verifyComponent prog = verifySignatures (ML.map Just prog)

verifyProjectedComponent :: Bodies TE -> M.Map String ([Kind],Kind) -> Bool
verifyProjectedComponent prog sigs = verifySignatures prog sigs M.empty

verifySignatures :: ScalarBody e => Bodies e -> M.Map String ([Kind],Kind) -> M.Map String ([Kind],Kind) -> Bool
verifySignatures prog sigs imports = maybe False (const True) (evalStateT check (Solve 0 M.empty known))
  where
    known = M.map (\(args,result) -> (map Known args,Known result)) (M.union sigs imports)
    check = mapM_ member (M.toList sigs)
    member (f,sig) = do
      (ps,b) <- lift (M.lookup f prog >>= id)
      checkBody prog ps sig b
