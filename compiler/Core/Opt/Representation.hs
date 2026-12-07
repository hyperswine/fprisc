module Core.Opt.Representation (filterRequirements) where
import Data.Functor.Identity (Identity(..))
import Representation.Contract (Rep)
import Core.Syntax
import qualified Data.Map.Strict as M

-- Both consumers project the same checked erasure. Resource analysis removes
-- every requirement. ARC keeps the ones its completed unit layout admits.
filterRequirements :: (Rep -> Bool) -> Prog -> Prog
filterRequirements keep=M.map (fmap go)
  where
    go (CRequireRep rep value) | not (keep rep)=go value
    go e=runIdentity (traverseCoreChildren (const (Identity . go)) e)
