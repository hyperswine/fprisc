-- Intent: Which types of a program are linear, read off their declarations.
-- `owners` is for the source-level linearity check (Frontend.Linearity, and
-- Infer, which gives it the types of the program's parts): which types are
-- declared linear (`T 1`), and what every type holds in its fields. To that check
-- a type is as linear as what it holds, however it is declared.
--
-- `declaredLinear` is the first part alone, for the typed Core. It counts no
-- uses, and its lint compares each shape with what Ownership.TypeShape.linShapeT
-- makes of these same names, so the two lists must not be mixed up there.
module Frontend.LinearTypes (declaredLinear, owners) where

import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import Frontend.Syntax
import Ownership.Shape (LShape (..), Owners (..), nonOwningCon)

declaredLinear :: [STop] -> [Name]
declaredLinear tops = S.toList (S.fromList [n | TType n True _ _ <- tops])

-- What a type holds is found from the owners upwards, along `users`, so a program
-- pays for the types that hold one and not for all that it has.
--
-- A generic type's parameter is not counted: `Box a` is as linear as the type it is
-- used at (Ownership.Shape.LCon).
owners :: [STop] -> Owners
owners tops = Owners declared held
  where
    held = M.fromListWith (++) $
      [(n, [LAns]) | n <- S.toList (above users (const True) [answer])]
        ++ [(n, [LCon owner True []]) | owner <- S.toList declared, n <- S.toList (above users (`S.notMember` declared) [owner])]

    -- `T = M.T.` is another name of a type, and linear with it
    declared = S.fromList names `S.union` above (edges [(n, [target]) | TAlias n target <- tops]) (const True) names
      where names = declaredLinear tops

    users = edges
      ( [(n, concatMap mentions (concatMap snd cs)) | TType n _ _ cs <- tops]
          ++ [(n, concatMap (mentions . snd) fs) | TShape n fs <- tops]
          ++ [(n, [target]) | TAlias n target <- tops] )
    edges uses = M.fromListWith (++) [(used, [n]) | (n, us) <- uses, used <- us]

    -- The types that lead to one of these, through types that are `open`: one that is
    -- declared linear is an owner whatever resource it holds, so nothing is said of
    -- that, but it owes the answer to a request in it as any other type does.
    above from open = grow S.empty
      where
        grow seen [] = seen
        grow seen (n : rest) =
          let new = [u | u <- M.findWithDefault [] n from, open u, S.notMember u seen]
           in grow (foldr S.insert seen new) (new ++ rest)

    -- The types that a value of this one has values of. A function has none until it
    -- is called, and a handle's parameter is what its mailbox takes.
    mentions ty = case ty of
      TCon "Reply" (_ : _) -> [answer]
      TCon n as -> n : (if nonOwningCon n then [] else concatMap mentions as)
      TTup ts -> concatMap mentions ts
      TRecT fs _ -> concatMap (mentions . snd) fs
      _ -> []

    -- The built-in `Reply`, which always has its parameter: a request is answered
    -- exactly once, so losing or copying what holds one would lose or copy the
    -- answer (docs/2026-12-13-TYPED-ACTORS-T4.md). A program's own type of that name
    -- has none, and is a type like any other: hence a name that no type can have.
    answer = "Reply _"
