-- Per-caller application evidence supplements the callee's ABI declaration.
-- A retained recursive checking assumption is not a proof that this occurrence
-- has a copyable result, even when the eventual public result is copyable.
module Core.Region.CallSites (CallSites,callSites,mayCopyResult) where
import qualified Core.Typed.Syntax as T
import Core.Typed.Walk
import qualified Core.Region.Syntax as R
import qualified Core.Region.Types as Region
import Control.Monad (unless)
import Data.Functor.Const (Const(..))
import qualified Data.Map.Strict as M

newtype CallSites=CallSites (M.Map String (M.Map String Bool))

callSites :: Region.ValueModel -> M.Map String Int -> M.Map String T.Function -> Either String CallSites
callSites model arities functions=CallSites <$> M.traverseWithKey one functions
  where
    one name f=do
      unless (name==T.functionName f && M.lookup name arities==Just (length (T.functionParameters f)))
        (Left ("region call sites: checked owner/physical arity mismatch at "++name))
      let scope=M.fromList [(T.binderId b,b) | b<-T.functionParameters f++allBinders (T.functionBody f)]
          walk e=foldl (M.unionWith (&&)) own
            (getConst (mapChildrenM (Const . (:[]) . walk) e))
            where own=case R.decodeCall scope e of
                    Just (target,args) | not (null args),M.lookup target arities==Just (length args)->
                      M.singleton target (Region.copyable model (T.exprType e))
                    _->M.empty
      pure (walk (T.functionBody f))

-- The existing plan records target names per caller. Every saturated typed
-- occurrence of that target must therefore have a copyable result. Unknown
-- checked sites are denied; missing owners never acquire compatibility trust.
mayCopyResult :: CallSites -> String -> String -> Bool
mayCopyResult (CallSites callers) owner target =
  (M.lookup owner callers >>= M.lookup target) == Just True
