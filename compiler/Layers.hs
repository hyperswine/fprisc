-- Layers.hs: the std layer gate (v1.0 core spec Q7;
-- docs/2026-12-09-STD-LAYER-GATE.md).
--
-- Layers order dependencies: core < builtin < base < extbase. A layered
-- library is a directory holding `layers.tsv` (std ships one); a module in
-- it, or one directory below it, is classified by its row there, never by
-- what its path is called. The gate walks the import graph that resolution
-- produced (Modules.lrGraph) and finds three things:
--
--   * a layered module importing a module of a higher layer (wrong whatever
--     the program's profile is);
--   * a layered module above the root profile's ceiling, with the shortest
--     chain of imports that reaches it;
--   * a module beside a catalogue that has no row in it (a toolchain fault,
--     not implicit core).
--
-- Unused imports count: the graph is every `use` line, before any pruning.
-- A module resolved from the `.fpr` store has no layer here (its identity is
-- a hash, and no release-owned hash-to-layer map exists yet); its own
-- imports are still walked.
module Layers
  ( Finding (..),
    LayerReport (..),
    layerReport,
    renderFinding,
    profileCeiling,
  )
where

import Control.Monad (foldM)
import Data.Char (isSpace, toUpper)
import Data.List (intercalate, isInfixOf, sortOn)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Modules (GraphNode (..))
import System.Directory (doesFileExist, getCurrentDirectory)
import System.FilePath (dropExtension, makeRelative, takeDirectory, takeFileName, (</>))

layerNames :: [String]
layerNames = ["core", "builtin", "base", "extbase", "app"]

rank :: String -> Int
rank l = length (takeWhile (/= l) layerNames)

-- The highest layer a root profile may reach. Sol is the hosted profile: it
-- admits every layer; whether Sol implements a module's primitives is a
-- separate question with its own diagnostic.
profileCeiling :: String -> String
profileCeiling p = case p of
  "builtin" -> "builtin"
  "base" -> "base"
  _ -> "extbase"

shown :: String -> String
shown l = case l of
  "core" -> "Core"
  "builtin" -> "Builtin"
  "base" -> "Base"
  "extbase" -> "ExtBase"
  "app" -> "application"
  _ -> l

data Finding
  = -- importer (file, line, name, layer) and the higher module (name, layer)
    Upward FilePath Int String String String String
  | -- profile, chain of (file, line) from the root, the module (name, layer)
    AboveProfile String [(FilePath, Int)] String String
  | -- a module beside a catalogue without a row: (file, catalogue)
    Unrowed FilePath FilePath
  | -- a catalogue row that names no layer: (catalogue, module, the word)
    BadRow FilePath String String
  deriving (Eq, Show)

data LayerReport = LayerReport
  { lrFindings :: [Finding],
    lrPinned :: [FilePath] -- store blobs in the graph: no layer is known for them
  }

data Class = NotLayered | Layered String String | NoRow FilePath

type Catalogue = M.Map String String

-- a catalogue file: `MODULE<TAB>LAYER[<TAB>note]`, `#` comments
readCatalogue :: FilePath -> IO (Catalogue, [Finding])
readCatalogue file = do
  src <- readFile file
  let rows = [ws | l <- lines src, not (null (dropWhile isSpace l)), take 1 l /= "#", let ws = splitTabs l]
      good = [(m, l) | m : l : _ <- rows, l `elem` layerNames]
      bad = [BadRow file m l | m : l : _ <- rows, l `notElem` layerNames]
  length src `seq` pure (M.fromList good, bad)
  where
    splitTabs l = case break (== '\t') l of
      (a, []) -> [a]
      (a, _ : rest) -> a : splitTabs rest

-- the catalogue that covers a file: beside it, or one directory up
catalogueFor :: M.Map FilePath (Maybe (Catalogue, [Finding])) -> FilePath -> IO (M.Map FilePath (Maybe (Catalogue, [Finding])), Maybe FilePath)
catalogueFor seen path = go seen [takeDirectory path, takeDirectory (takeDirectory path)]
  where
    go s [] = pure (s, Nothing)
    go s (d : ds) = case M.lookup d s of
      Just (Just _) -> pure (s, Just d)
      Just Nothing -> go s ds
      Nothing -> do
        ok <- doesFileExist (d </> "layers.tsv")
        if ok
          then do
            c <- readCatalogue (d </> "layers.tsv")
            pure (M.insert d (Just c) s, Just d)
          else go (M.insert d Nothing s) ds

-- layerReport profile graph: the findings for one compiled root. The
-- profile is the one the program DECLARED (its profile line, the project's,
-- or --profile); Nothing, for a program that declares none, skips the
-- ceiling and keeps the other two checks.
layerReport :: Maybe String -> (GraphNode, [GraphNode]) -> IO LayerReport
layerReport declared (root0, units) = do
  cwd <- getCurrentDirectory
  -- a library build's root is a one-line importer of the file itself
  let selfImported = [u | u <- units, gnPath u == gnPath root0, gnHash u `elem` [h | (_, _, h) <- gnUses root0]]
      root = case selfImported of
        u : _ -> u {gnHash = ""}
        [] -> root0
      nodes = root : [u | u <- units, null selfImported || gnPath u /= gnPath root]
  (cats, classes) <-
    foldM
      ( \(s, acc) n -> do
          (s', dir) <- catalogueFor s (gnPath n)
          let cls = case dir of
                Nothing -> NotLayered
                Just d ->
                  let key = map (\c -> if c == '\\' then '/' else c) (makeRelative d (dropExtension (gnPath n)))
                      name = takeFileName d ++ "/" ++ key
                   in case s' M.! d of
                        Just (cat, _) -> maybe (NoRow (d </> "layers.tsv")) (Layered name) (M.lookup key cat)
                        Nothing -> NotLayered
          pure (s', M.insert (gnPath n) cls acc)
      )
      (M.empty, M.empty)
      nodes
  let rel p = let r = makeRelative cwd p in if take 2 r == ".." || null r then p else r
      classOf n = M.findWithDefault NotLayered (gnPath n) classes
      -- one node per hash; where two files hold one content, a layered one stands for it
      byHash =
        M.fromListWith
          (\new old -> case classOf old of Layered _ _ -> old; _ -> new)
          [(gnHash u, u) | u <- reverse (drop 1 nodes)]
      dep h = M.lookup h byHash
      badRows = [BadRow (rel c) m l | Just (_, bs) <- M.elems cats, BadRow c m l <- bs]
      unrowed = [Unrowed (rel (gnPath n)) (rel c) | n <- nodes, NoRow c <- [classOf n]]
      upward =
        [ Upward (rel (gnPath n)) line name layer dname dlayer
          | n <- nodes,
            Layered name layer <- [classOf n],
            (line, _, h) <- gnUses n,
            Just d <- [dep h],
            Layered dname dlayer <- [classOf d],
            rank dlayer > rank layer
        ]
      -- a layered root is compiled at its own layer when that is the higher
      profile = maybe "" id declared
      ceiling = case classOf root of
        Layered _ l | rank l > rank (profileCeiling profile) -> l
        _ -> profileCeiling profile
      above = if declared == Nothing then [] else walk S.empty [(root, [])] []
      walk _ [] found = reverse found
      walk visited ((n, chain) : queue) found =
        let steps = [(d, chain ++ [(rel (gnPath n), line)]) | (line, _, h) <- gnUses n, Just d <- [dep h]]
            (visited', queue', found') = foldl visit (visited, [], found) steps
         in walk visited' (queue ++ reverse queue') found'
      visit (vis, q, fnd) (d, chain)
        | S.member (gnHash d) vis = (vis, q, fnd)
        | Layered name layer <- classOf d, rank layer > rank ceiling = (S.insert (gnHash d) vis, q, AboveProfile profile chain name layer : fnd)
        | otherwise = (S.insert (gnHash d) vis, (d, chain) : q, fnd)
      pinned = sortOn id [rel (gnPath n) | n <- nodes, ".fpr/store/" `isInfixOf` gnPath n]
  pure (LayerReport (badRows ++ unrowed ++ upward ++ above) pinned)

at :: FilePath -> Int -> String
at f line = if line > 0 then f ++ ":" ++ show line else f

renderFinding :: Finding -> String
renderFinding f = case f of
  Upward file line name layer dname dlayer ->
    at file line ++ ": " ++ shown layer ++ " module " ++ name ++ " cannot import " ++ shown dlayer ++ " module " ++ dname
      ++ "\n  Imports between layered modules only go down: core < builtin < base < extbase."
  AboveProfile profile chain name layer ->
    let (file, line) = last chain
     in at file line ++ ": profile " ++ profile ++ " cannot import " ++ shown layer ++ " module " ++ name
          ++ (if length chain > 1 then "\n  " ++ intercalate " -> " (map (uncurry at) chain ++ [name]) else "")
          ++ "\n  This profile allows " ++ allowed (profileCeiling profile) ++ "."
          ++ (if layer == "app" then "" else "\n  The program's first line decides: `profile " ++ layer ++ ".`")
  Unrowed file cat ->
    file ++ ": no row in " ++ cat ++ "\n  Every module beside a layer catalogue declares its layer there."
  BadRow cat m l ->
    cat ++ ": " ++ m ++ " has the unknown layer `" ++ l ++ "` (one of " ++ unwords layerNames ++ ")"
  where
    allowed c = case [capital (shown l) | l <- takeWhile (/= "app") layerNames, rank l <= rank c] of
      [one] -> one
      ls -> intercalate ", " (init ls) ++ " and " ++ last ls
    capital (c : cs) = toUpper c : cs
    capital [] = []
