{-# LANGUAGE PatternSynonyms #-}
-- Intent: the matcher behind @--engine vm@. 'withVM' gives the driver an
-- 'Apply' that answers exactly as 'SRS.Engine.reference' does, computed by
-- the Sol VM. It is slower: every call converts the term to VM values and the
-- result back, so the reference matcher is the default.
--
-- Lower each rule to a closed, first-order Sol function. Each invocation
-- returns either a miss or a constructed result. The engine owns traversal,
-- reduction budgets and enumeration across functions, including ties.
module SRS.Bytecode (withVM) where

import Control.Exception (bracket)
import Data.IORef
import qualified Data.Map.Strict as M
import System.Mem.StableName (StableName, makeStableName)
import SRS.Syntax
import SRS.Engine (Apply)
import Sol.Bytecode (compileProg)
import Sol.Lang (Core(..))
import Sol.Txn (newTx,txCleanup)
import Sol.VM (VMEnv(..),Value(..),pattern VStr,execFn,fuelQuantum,newActorRuntime,shutdownActorRuntime)

-- Private tags. Variant encodes arity, field zero carries the symbol.
termTag, resultTag :: Int
termTag = 1001
resultTag = 1002

encode :: Term -> Value
encode (Node name xs) = VData termTag (length xs) (VStr name : map encode xs)
encode (Var _) = error "SRS invariant: VM input must be ground"

-- Finish the whole term, names included. The engine keeps the parts that a rule
-- only moved, so whatever is left undone here gains a layer at every step.
decode :: Value -> Term
decode (VData t ar (VStr name:xs)) | t==termTag && ar==length xs =
  let ys = map decode xs in name `seq` foldr seq (Node name ys) ys
decode _ = error "SRS invariant: VM generated malformed term"

lower :: Rule -> ([String], Core)
lower r = (["root"], compile 0 M.empty [(lhs r,CVar "root")])
  where
    miss = CMk resultTag 0 []
    equal a b = CApp (CApp (CVar "==") a) b
    compile :: Int -> M.Map String Core -> [(Term,Core)] -> Core
    compile _ env [] = CMk resultTag 1 [build env (rhs r)]
    compile i env ((pat,src):todo) =
      let field = "field" ++ show i
          v = CVar field
          next = compile (i+1)
       in CLet field src $ case pat of
            Var x -> case M.lookup x env of
              Nothing -> next (M.insert x v env) todo
              Just prior -> CIf (equal prior v) (next env todo) miss
            Node name xs ->
              let more = zipWith (\p j -> (p,CProj j v)) xs [1..]
               in CIf (CTagEq termTag (length xs) v)
                    (CIf (equal (CProj 0 v) (CStr name)) (next env (more ++ todo)) miss) miss
    build env (Var v) = env M.! v
    build env (Node name xs) = CMk termTag (length xs) (CStr name : map (build env) xs)

-- Only constructors, projections, lexical bindings, branches and equality
-- can be emitted. No script source, host functions or scheduler participate.
withVM :: Model -> (Apply -> IO a) -> IO a
withVM model action = bracket newTx txCleanup $ \tx ->
  bracket newActorRuntime shutdownActorRuntime $ \actors -> do
    fuel <- newIORef fuelQuantum
    ticks <- newIORef 0
    lastTerm <- newIORef (Nothing :: Maybe (StableName Term, Value))
    let key r = "rule" ++ show (rid r)
        core = M.fromList [(key r, lower r) | r <- equations model ++ transitions model]
        code = compileProg M.empty core
        env = VMEnv "" "" M.empty M.empty code core Nothing Nothing Nothing M.empty fuel ticks tx actors Nothing
        -- Several rules are tried on one term in a row: encode it once.
        -- The stable name identifies the same heap object, never a copy.
        encoded t = do
          name <- t `seq` makeStableName t
          cached <- readIORef lastTerm
          case cached of
            Just (prior,value) | prior == name -> pure value
            _ -> do
              let value = encode t
              writeIORef lastTerm (Just (name,value))
              pure value
        execute r t = do
          input <- encoded t
          result <- execFn env (key r) [input]
          case result of
            VData k 0 [] | k==resultTag -> pure Nothing
            VData k 1 [value] | k==resultTag -> pure (Just $! decode value)
            _ -> fail "SRS invariant: malformed rule result"
    action execute
