-- Compiler Layout casts are representation identities. Keep their erasure in
-- one owner so region/cost analysis and native emission see the same program.
module Core.Opt.Representation (eraseLayoutCasts, filterRequirements) where
import Data.Functor.Identity (Identity(..))
import Representation.Contract (Rep)
import Core.Syntax
import qualified Data.Map.Strict as M

eraseLayoutCasts :: Prog -> Prog
eraseLayoutCasts=M.map (fmap go)
  where
    go c=case c of
      CApp (CVar "$cast") x->go x
      _->runIdentity (traverseCoreChildren (const (Identity . go)) c)

-- Both consumers project the same checked erasure. Resource analysis removes
-- every requirement. ARC keeps the ones its completed unit layout admits.
filterRequirements :: (Rep -> Bool) -> Prog -> Prog
filterRequirements keep=M.map (fmap go)
  where
    go (CRequireRep rep value) | not (keep rep)=go value
    go e=runIdentity (traverseCoreChildren (const (Identity . go)) e)
