-- Compiler Layout casts are representation identities. Keep their erasure in
-- one owner so region/cost analysis and native emission see the same program.
module Core.Opt.Representation (eraseLayoutCasts) where
import Data.Functor.Identity (Identity(..))
import Core.Syntax
import qualified Data.Map.Strict as M

eraseLayoutCasts :: Prog -> Prog
eraseLayoutCasts=M.map (fmap go)
  where
    go c=case c of
      CApp (CVar "$cast") x->go x
      _->runIdentity (traverseCoreChildren (const (Identity . go)) c)
