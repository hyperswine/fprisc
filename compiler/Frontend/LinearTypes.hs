-- The types that owe an answer: the built-in `Reply`, and every type with a
-- field that holds one, since losing or copying a request would lose or copy the
-- answer it asks for (docs/2026-12-13-TYPED-ACTORS-T4.md). Only the source-level
-- linearity checker knows them: to the compiler such a value is plain data. A
-- type declared `T 1` owns a resource and is listed apart (`declaredLinear`).
-- The built-in `Reply` always has its parameter: a program's own `Reply` without
-- one is another type. A generic type's parameter is not counted: `Box a` is as
-- linear as the type it is used at (Ownership.Shape).
module Frontend.LinearTypes (declaredLinear, answerTypes) where

import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import Frontend.Syntax
import Ownership.Shape (handleTypes)

declaredLinear :: [STop] -> [Name]
declaredLinear tops = S.toList (S.fromList [n | TType n True _ _ <- tops])

-- records are left out: one is the fields it names, and their shapes say it
answerTypes :: [STop] -> [Name]
answerTypes tops = [n | n <- S.toList (grow (S.singleton "Reply") ["Reply"]), S.notMember n apart]
  where
    apart = S.fromList ([n | TShape n _ <- tops] ++ declaredLinear tops)
    -- what each type's fields mention, outside a function type and outside the
    -- parameter of a mailbox or an address
    fields = M.fromListWith (++) $
      [(n, concatMap held (concatMap snd cs)) | TType n False _ cs <- tops]
        ++ [(n, concatMap (held . snd) fs) | TShape n fs <- tops]
        ++ [(n, [target]) | TAlias n target <- tops]
    users = M.fromListWith (++) [(used, [n]) | (n, uses) <- M.toList fields, used <- uses]
    grow seen [] = seen
    grow seen (n : rest) =
      let new = [u | u <- S.toList (S.fromList (M.findWithDefault [] n users)), S.notMember u seen]
       in grow (foldr S.insert seen new) (new ++ rest)
    held ty = case ty of
      TCon "Reply" [] -> []
      TCon n as -> n : (if n `elem` handleTypes then [] else concatMap held as)
      TTup ts -> concatMap held ts
      TRecT fs _ -> concatMap (held . snd) fs
      _ -> []
