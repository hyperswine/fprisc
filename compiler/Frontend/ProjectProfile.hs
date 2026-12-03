-- The profile default a project gives its files
-- (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md §1).
--
-- A file's own profile line decides its language profile and its features.
-- A file that has no line takes the default of the project it lives in: the
-- `profile = "sol, effects"` string under `[project]` in the nearest
-- `fpr.toml` above it. Files under `.fpr/` (fetched packages, the store) and
-- files outside any project have no default. `fpr` validates the manifest
-- (sol-vm/Project.hs); this reader only finds the string.
module Frontend.ProjectProfile
  ( parseProfileString,
    projectFeatures,
    programFor,
    featuresTag,
  )
where

import Control.Exception (IOException, try)
import Data.Char (isSpace)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (dropWhileEnd, isPrefixOf)
import qualified Data.Map.Strict as M
import Data.Void (Void)
import Frontend.Normalize (effectiveFeatures, featureNames, profileNames)
import Frontend.Parser (programWith)
import Frontend.Syntax (STop)
import System.Directory (doesFileExist, makeAbsolute)
import System.FilePath (splitDirectories, takeDirectory, takeFileName, (</>))
import System.IO.Unsafe (unsafePerformIO)
import Text.Megaparsec (Parsec)

-- "sol, effects" -> ("sol", ["effects"]): one language profile, then features.
parseProfileString :: String -> Either String (String, [String])
parseProfileString s = case map trim (splitOn ',' s) of
  [] -> Left "a profile is a language profile, then features: \"base, effects\""
  lang : features
    | lang `elem` featureNames -> Left ("`" ++ lang ++ "` is a feature, not a language profile: name the profile first (\"base, " ++ lang ++ "\")")
    | lang `notElem` profileNames -> Left ("unknown profile `" ++ lang ++ "` (known: " ++ unwords profileNames ++ ")")
    | f : _ <- filter ((`notElem` featureNames) . dropWhile (== '-')) features -> Left ("unknown feature `" ++ f ++ "` (known: " ++ unwords featureNames ++ ")")
    | otherwise -> Right (lang, effectiveFeatures lang features)
  where
    splitOn c xs = case break (== c) xs of
      (a, _ : rest) -> a : splitOn c rest
      (a, []) -> [a]

trim :: String -> String
trim = dropWhileEnd isSpace . dropWhile isSpace

-- directory -> the features its nearest manifest gives
{-# NOINLINE directoryFeatures #-}
directoryFeatures :: IORef (M.Map FilePath [String])
directoryFeatures = unsafePerformIO (newIORef M.empty)

-- The default features for a source file that has no profile line.
projectFeatures :: FilePath -> IO [String]
projectFeatures path
  | take 1 path `elem` ["", "<"] = pure [] -- "<eval>", "<repl>": no file
  | otherwise = do
      absolute <- makeAbsolute path
      let dir = takeDirectory absolute
      if ".fpr" `elem` splitDirectories dir then pure [] else lookupDir dir
  where
    lookupDir dir = do
      known <- readIORef directoryFeatures
      case M.lookup dir known of
        Just fs -> pure fs
        Nothing -> do
          fs <- search dir
          atomicModifyIORef' directoryFeatures (\m -> (M.insert dir fs m, ()))
          pure fs
    search dir = do
      let manifest = dir </> "fpr.toml"
          parent = takeDirectory dir
      here <- doesFileExist manifest
      if here
        then manifestFeatures manifest
        else if parent == dir || takeFileName dir == ".fpr" then pure [] else lookupDir parent

manifestFeatures :: FilePath -> IO [String]
manifestFeatures file = do
  r <- try (readFile file) :: IO (Either IOException String)
  pure $ case r of
    Left _ -> []
    Right text -> go "" (lines text)
  where
    go _ [] = []
    go section (l : rest)
      | "[" `isPrefixOf` t = go (takeWhile (/= ']') (drop 1 t)) rest
      | section == "project", (key, '=' : value) <- break (== '=') t, trim key == "profile" =
          case reads (trim value) :: [(String, String)] of
            [(s, _)] | Right (_, fs) <- parseProfileString s -> fs
            _ -> []
      | otherwise = go section rest
      where
        t = trim (takeWhile (/= '#') l)

-- The grammar for one file, with its project's default applied.
programFor :: FilePath -> IO (Parsec Void String [STop])
programFor path = programWith <$> projectFeatures path

-- What a parse cache adds to its key so a manifest change is not read stale.
featuresTag :: [String] -> String
featuresTag [] = ""
featuresTag fs = "\0features:" ++ unwords fs
