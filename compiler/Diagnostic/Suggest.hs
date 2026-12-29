-- Diagnostic/Suggest.hs -- one spelling correction, when there is only one.
--
-- Intent: every "I can't find X" message offers the same kind of help, a
-- single name that is one typing slip away, and offers nothing when two
-- names are that close (a guess between them would be wrong half the time,
-- docs/2026-12-29-DIAGNOSTIC-STYLE.md rule 4). The inference pass had this
-- for names in scope; fields, constructors in patterns, types, sigs,
-- effects, operations, subcommands, options and module files now ask the
-- same question here, so "near" means one thing across the toolchain.
module Diagnostic.Suggest
  ( near,
    closest,
    didYouMean,
    listed,
    closestOption,
    closestModule,
  )
where

import Control.Exception (SomeException, try)
import Data.List (nub)
import System.Directory (listDirectory)
import System.FilePath (dropExtension, takeDirectory, takeExtension, takeFileName, (</>))

-- One slip apart: a letter changed, added or dropped, or two neighbours
-- swapped. Equal names are not near: there is nothing to correct.
near :: String -> String -> Bool
near (a : as) (b : bs)
  | a == b = near as bs
  | otherwise =
      as == bs || as == b : bs || a : as == bs
        || case (as, bs) of
          (x : xs, y : ys) -> a == y && b == x && xs == ys
          _ -> False
near xs ys = length xs + length ys == 1

-- The one candidate near `name`. Names under three letters get no guess:
-- every other short name is one slip from them.
closest :: String -> [String] -> Maybe String
closest name candidates
  | length name >= 3, [one] <- take 2 (nub [c | c <- candidates, c /= name, near name c]) = Just one
  | otherwise = Nothing

-- The sentence that follows a "can't find" message, with a leading space, or
-- nothing. The guess goes in backticks, as code is everywhere else.
didYouMean :: Maybe String -> String
didYouMean = maybe "" (\x -> " Did you mean `" ++ x ++ "`?")

-- "`a`", "`a` and `b`", "`a`, `b` and `c`": names in a sentence, in the
-- order given.
listed :: [String] -> String
listed names = case map (\n -> "`" ++ n ++ "`") names of
  [] -> ""
  [a] -> a
  xs -> foldr1 (\a b -> a ++ ", " ++ b) (init xs) ++ " and " ++ last xs

-- An option against the spellings a command takes. A spelling that ends in
-- `=` takes a value (`--prelude=`); it is compared with the part of the
-- option up to its `=`, and the answer keeps the value that was typed.
closestOption :: String -> [String] -> Maybe String
closestOption option spellings = case closest option whole of
  Just one -> Just one
  Nothing -> case break (== '=') option of
    (key, '=' : value) | [one] <- take 2 (nub [k | k <- keys, k /= key ++ "=", near (key ++ "=") k]) -> Just (one ++ value)
    _ -> Nothing
  where
    whole = [s | s <- spellings, take 1 (reverse s) /= "="]
    keys = [s | s <- spellings, take 1 (reverse s) == "="]

-- A module that is not where `use "DIR/NAME"` looks: the one file with one
-- of `suffixes` in the same folder under one of `roots` whose name is near
-- NAME, written as the `use` would write it. Folders that cannot be read count as
-- empty; a miss must never turn into a second error.
closestModule :: [FilePath] -> [String] -> String -> IO (Maybe String)
closestModule roots suffixes spec = do
  found <- concat <$> mapM names roots
  pure (rewrite <$> closest leaf found)
  where
    folder = takeDirectory spec
    leaf = takeFileName spec
    rewrite n = if folder == "." && take 2 spec /= "./" then n else folder </> n
    names root = do
      r <- try (listDirectory (root </> folder)) :: IO (Either SomeException [FilePath])
      pure [dropExtension f | f <- either (const []) id r, takeExtension f `elem` suffixes]
