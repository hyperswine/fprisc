-- Verify scalar and projected callback bodies under their declared raw-word
-- ABI. Unification variables are local proof obligations for expressions
-- and reachable helpers. No inferred signature leaves this module.
--
-- Cross-reference: AOT raw-word specialization uses `Kind` (KI/KD/KS/KB:
-- raw Int, F64, F32, boxed), whereas Sol's JIT uses `Sol.JitCore.JTy`
-- (JB/JI/JD/JW: bottom, exact i64, inexact f64, ambiguous numeric). They are
-- intentionally separate lattices; see `compiler/Sol/JitCore.hs`.
module KernelKinds (verifyBody, verifyComponent) where
import Core.Syntax (Core(..), Prog, spineOf)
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
function :: Prog -> String -> K ([Term],Term)
function prog f = do
  Solve _ _ fs <- get
  case M.lookup f fs of
    Just sig -> pure sig
    Nothing -> do
      (ps,b) <- lift (M.lookup f prog)
      args <- mapM (const fresh) ps; result <- fresh
      modify (\(Solve i s tab) -> Solve i s (M.insert f (args,result) tab))
      actual <- expr prog (M.fromList (zip ps args)) b
      unify result actual
      pure (args,result)
expr :: Prog -> M.Map String Term -> Core -> K Term
expr prog env e = case spineOf e of
  (CVar "f64frombits",[CInt _,CInt _]) -> pure (Known KD)
  (CVar "f32frombits",[CInt _]) -> pure (Known KS)
  (CVar t,[CInt _]) | t == entryTickName -> pure (Known KI)
  (CVar op,[a,b]) | M.notMember op prog, Just (input,output) <- primitive op -> do
    x <- expr prog env a; y <- expr prog env b
    if op `elem` ["==","!="] then unify x y else unify x (Known input) >> unify y (Known input)
    pure (Known output)
  (CVar f,as@(_:_)) | M.member f prog, M.notMember f env -> do
    (ps,r) <- function prog f
    guard (length ps == length as)
    xs <- mapM (expr prog env) as; zipWithM_ unify ps xs; pure r
  _ -> case e of
    CVar n -> lift (M.lookup n env)
    CInt _ -> pure (Known KI)
    CMk 1 _ [] -> pure (Known KB)
    CTagEq 1 _ x -> do t <- expr prog env x; unify t (Known KB); pure (Known KB)
    CLet n a b -> do t <- expr prog env a; expr prog (M.insert n t env) b
    CIf c a b -> do
      t <- expr prog env c; unify t (Known KB)
      x <- expr prog env a; y <- expr prog env b; unify x y; pure x
    CErr _ -> fresh
    _ -> lift Nothing
primitive :: String -> Maybe (Kind,Kind)
primitive op = do
  (k,o) <- case splitAt 4 op of
    ("F64.",o) -> Just (KD,o)
    ("F32.",o) -> Just (KS,o)
    _ -> Just (KI,op)
  guard (o `elem` ["+","-","*","/","==","!=","<",">","<=",">="])
  pure (k,if o `elem` ["+","-","*","/"] then k else KB)
verifyBody :: Prog -> [String] -> ([Kind],Kind) -> Core -> Bool
verifyBody prog ps sig body =
  maybe False (const True) (evalStateT (checkBody prog ps sig body) (Solve 0 M.empty M.empty))

checkBody :: Prog -> [String] -> ([Kind],Kind) -> Core -> K ()
checkBody prog ps (ks,r) body = do
  guard (length ps == length ks)
  actual <- expr prog (M.fromList (zip ps (map Known ks))) body
  unify actual (Known r)

-- Check given signatures for one component instead of inferring them: every
-- member body must type under its own signature, with callees inside the
-- component and imports fixed. A position the body never constrains (a
-- parameter only passed along) is accepted, which inference cannot do.
verifyComponent :: Prog -> M.Map String ([Kind],Kind) -> M.Map String ([Kind],Kind) -> Bool
verifyComponent prog sigs imports = maybe False (const True) (evalStateT check (Solve 0 M.empty known))
  where
    known = M.map (\(args,result) -> (map Known args,Known result)) (M.union sigs imports)
    check = mapM_ member (M.toList sigs)
    member (f,sig) = do
      (ps,b) <- lift (M.lookup f prog)
      checkBody prog ps sig b
