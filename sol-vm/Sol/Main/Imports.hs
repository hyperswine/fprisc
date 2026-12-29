{-# LANGUAGE LambdaCase #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Intent: From a script's text to one program: `expandUses` splices in the modules
-- that it names, each once by its content hash and under names of its own;
-- `aliasStructRefs` then writes the target for every alias, in expressions, patterns
-- and types, so that no later pass has to know that a name has two spellings. The
-- native compiler does both in Modules and Frontend.LinearForms.
--
-- Sol.Main.Imports — compile-time `use` module expansion and struct/alias
-- reference rewriting.

module Sol.Main.Imports where

import qualified Compiler.Editor as Editor
import Control.Monad (forM, unless, when)
import Data.IORef
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Effects (fileHasEffects)
import Safety (actorProtocolPaths)
import System.Directory (canonicalizePath)
import qualified Layers
import Modules (GraphNode (..))
import Sol.Cache (ImportStamp, sourceDigest)
import Sol.Diagnostic (diagnostic, verbose)
import Sol.Lang
import Sol.Mod (parseCachedSource, resolveModuleParsedWith)
import System.Environment (lookupEnv)
import System.Exit (exitFailure)
import System.FilePath (takeDirectory, takeExtension, (</>))
import System.IO (hPutStrLn, stderr)
import System.IO.Unsafe (unsafePerformIO)

-- For every name a spliced module defines: whether that module's file has
-- the `effects` feature. The effects check reads it to find the feature
-- boundary (a file without the feature may not use a name that needs a
-- named effect). One script runs per process, as with the statement
-- results in Sol.Hal.
{-# NOINLINE moduleEffects #-}
moduleEffects :: IORef (M.Map Name Bool)
moduleEffects = unsafePerformIO (newIORef M.empty)

-- What a spliced module itself calls a function or constructor of its own, by the name it
-- has in the script (`below` for `R.below`): a failure is told in the module's words, as
-- in a native program, which does not know the importer's alias (Precond.piShown).
{-# NOINLINE moduleNames #-}
moduleNames :: IORef (M.Map Name Name)
moduleNames = unsafePerformIO (newIORef M.empty)

-- ---- compile-time module import ---------------------------------------------
-- Recognize `m = use "name#hash".` at top level: resolve + hash-verify the
-- module, recursively expand ITS uses, rename every top-level definition
-- under the alias, and splice the result in front of the user tops.
--
-- DEDUP BY CONTENT HASH: two imports of the same module (directly, or
-- nested at any depth) splice ONCE. `seen` maps module hash -> the FINAL
-- fully-prefixed name of the canonical splice; later aliases just rewrite
-- their qualified references onto it. This is what keeps one type ONE type:
-- a PT built by a library's internal logic import unifies with the app's
-- own logic import because they are literally the same declarations.
expandUses :: Int -> String -> (FilePath -> IO Bool) -> IORef (S.Set Name) -> IORef (M.Map String String) -> IORef [ImportStamp] -> String -> FilePath -> [STop] -> IO [STop]
expandUses = expandUsesWith Editor.disabled

-- The std layer gate on Sol's import path (Layers.hs,
-- docs/2026-12-09-STD-LAYER-GATE.md): each expansion records the file it
-- expanded and the modules its `use` lines resolved to, keyed by module hash
-- ("" is the script), and the top-level call judges that graph with the
-- policy the compiler uses. Sol's profile admits every layer, so what it can
-- refuse is a layered module importing a higher one and a module beside a
-- catalogue with no row. FPR_LAYER_GATE=report prints the findings and goes
-- on; =off skips the gate.
{-# NOINLINE layerGraph #-}
layerGraph :: IORef (M.Map String GraphNode)
layerGraph = unsafePerformIO (newIORef M.empty)

-- The name each module the script uses is spliced under: the script's own name for it,
-- or that of the first place that reached it (`D.V` for the script's `V`, when its `D`
-- uses the same module). The script's `V.Value` is the program's `D.V.Value`.
{-# NOINLINE modulePlaces #-}
modulePlaces :: IORef (M.Map Name Name)
modulePlaces = unsafePerformIO (newIORef M.empty)

expandUsesWith :: Editor.Report -> Int -> String -> (FilePath -> IO Bool) -> IORef (S.Set Name) -> IORef (M.Map String String) -> IORef [ImportStamp] -> String -> FilePath -> [STop] -> IO [STop]
expandUsesWith report depth prefix isTrusted trustRef seenRef stampsRef impExt baseDir tops
  | null prefix = do
      writeIORef layerGraph M.empty
      out <- expandUsesIn ("", scriptNode, "") report depth prefix isTrusted trustRef seenRef stampsRef impExt baseDir tops
      gateSolImports report
      pure out
  | otherwise = expandUsesIn ("", baseDir </> "(module)", "") report depth prefix isTrusted trustRef seenRef stampsRef impExt baseDir tops
  where
    -- callers pass the script's directory, not its name; the script is not a
    -- module of a layered library, so its own place is never judged (below)
    scriptNode = baseDir </> "(script)"

-- the importer's (module hash, file, source), then expandUsesWith's arguments
expandUsesIn :: (String, FilePath, String) -> Editor.Report -> Int -> String -> (FilePath -> IO Bool) -> IORef (S.Set Name) -> IORef (M.Map String String) -> IORef [ImportStamp] -> String -> FilePath -> [STop] -> IO [STop]
expandUsesIn _ report 0 _ _ _ _ _ _ _ _ = Editor.problem report "import" "Module nesting too deep" Nothing >> diagnostic "[sol] use: module nesting too deep" >> exitFailure >> pure []
expandUsesIn (selfHash, selfPath, selfSrc) report depth prefix isTrusted trustRef seenRef stampsRef impExt baseDir tops = do
  let aliases = [(mn, spec) | TUse mn spec <- tops]
  usesRef <- newIORef []
  pairs <- forM aliases $ \(mn, spec) -> do
    srcRef <- newIORef ""
    let record file body = do
          writeIORef srcRef body
          case report of
            Nothing -> pure ()
            Just _ -> do
              Editor.source report file body
              parsed <- parseCachedSource file body
              case parsed of
                Right (_, ts) -> Editor.context report M.empty (M.mapKeys (\n -> prefix ++ mn ++ "." ++ n) (bindAnchors file body ts))
                Left _ -> pure ()
    r <- resolveModuleParsedWith record impExt baseDir spec
    Editor.resolvedImport report (if null selfHash then "" else selfPath) spec
      (case r of Left _ -> Nothing; Right (file, _, (_, pin), _) -> Just (file, "b3:" ++ pin, file))
    case r of
      Left e -> Editor.problem report "import" e Nothing >> diagnostic e >> exitFailure >> pure ([], (mn, mn))
      Right (mpath, h, (pinned, pin), mtops0) -> do
        approved <- isTrusted mpath
        -- The reserved prefix cannot name a source binding. It keeps this
        -- narrow capability separate from general library trust in the cache.
        when (takeExtension mpath == ".fpr") $ do
          paths <- actorProtocolPaths
          actual <- canonicalizePath mpath
          when (S.member actual paths) $ modifyIORef trustRef (<> S.fromList
            ["$actor:" ++ prefix ++ mn ++ "." ++ n | TBind n _ _ _ <- mtops0])
        msrc <- readIORef srcRef
        stamp <- sourceDigest msrc
        modifyIORef' stampsRef ((prefix ++ mn, mpath, stamp, approved) :)
        when approved $ modifyIORef trustRef (<> S.fromList
          ([prefix ++ mn ++ "." ++ n | TBind n _ _ _ <- mtops0]
           ++ [prefix ++ mn ++ "." ++ n ++ "." ++ f | TStruct n _ fs <- mtops0, (f, _) <- fs]))
        let featured = fileHasEffects mpath mtops0
        modifyIORef' moduleEffects (M.union (M.fromList [(prefix ++ mn ++ "." ++ n, featured) | TBind n _ _ _ <- mtops0]))
        modifyIORef' moduleNames (M.union (M.fromList [(prefix ++ mn ++ "." ++ n, n) | top <- mtops0, n <- case top of
          TBind n _ _ _ -> [n]
          TType _ _ _ cs -> map fst cs
          _ -> []]))
        unless pinned $
          verbose ("[sol] use (compile): " ++ spec ++ " resolves to " ++ spec ++ "#b3:" ++ pin ++ " (pin this)")
        modifyIORef' usesRef ((useLine selfSrc mn spec, spec, h) :)
        seen <- readIORef seenRef
        case M.lookup h seen of
          Just finalName -> do
            -- already spliced somewhere: alias onto the canonical copy
            let localName =
                  if prefix `isPrefixOf` finalName
                    then drop (length prefix) finalName
                    else finalName
            pure ([], (mn, localName))
          Nothing -> do
            modifyIORef' seenRef (M.insert h (prefix ++ mn))
            mtops1 <- expandUsesIn (h, mpath, msrc) report (depth - 1) (prefix ++ mn ++ ".") isTrusted trustRef seenRef stampsRef (takeExtension mpath) (takeDirectory mpath) mtops0
            let defs = [t | t <- mtops1, notEval t]
                own = topNames defs
                -- a name the module has only as an import is a value: in a
                -- written type it is not the module's (renameTopsTy, Sol.Lang)
                importOnly = importOnlyNames [a | TUse a _ <- mtops0] defs
                -- an .fpr module's references to Core builtins it does not
                -- define stay builtin (resolveCoreBuiltins, Sol.Lang)
                marks = if takeExtension mpath == ".fpr" then coreBuiltinMarks [n | n <- own, S.notMember n importOnly] else M.empty
                ownNames = M.fromList [(n, mn ++ "." ++ n) | n <- own]
                rn = M.union ownNames marks
                rnTy = M.union (M.withoutKeys ownNames importOnly) marks
            pure (renameTopsTy rn rnTy defs, (mn, mn))
  uses <- readIORef usesRef
  modifyIORef' layerGraph (M.insert selfHash (GraphNode selfPath selfHash (reverse uses)))
  let aliasMap = M.fromList (map snd pairs)
  when (null prefix) $ writeIORef modulePlaces aliasMap
  pure (concatMap fst pairs ++ qualifyUses aliasMap tops)
  where
    notEval TEval {} = False
    notEval _ = True

-- the line of `ALIAS = use "SPEC"` in a module's source (0 when unknown, as
-- for the script, whose source this module is not given)
useLine :: String -> String -> String -> Int
useLine src alias spec =
  case [n | (n, l) <- zip [1 ..] (lines src), quoted `isInfixOf` l, hit l] ++ [n | (n, l) <- zip [1 ..] (lines src), quoted `isInfixOf` l] of
    n : _ -> n
    [] -> 0
  where
    quoted = "use \"" ++ spec ++ "\""
    hit l = let t = dropWhile (== ' ') l in (alias ++ " ") `isPrefixOf` t || (alias ++ "=") `isPrefixOf` t

gateSolImports :: Editor.Report -> IO ()
gateSolImports report = do
  mode <- maybe "enforce" id <$> lookupEnv "FPR_LAYER_GATE"
  graph <- readIORef layerGraph
  case M.lookup "" graph of
    Just root | mode /= "off", not (null (gnUses root)) -> do
      r <- Layers.layerReport (Just "sol") (root, M.elems (M.delete "" graph))
      let script = gnPath root
          judged f = case f of
            Layers.Unrowed p _ -> not (script `isSuffixOf` p || p `isSuffixOf` script)
            _ -> True
          findings = map Layers.renderFinding (filter judged (Layers.lrFindings r))
      if mode == "report"
        then do
          mapM_ (\m -> hPutStrLn stderr ("layer: " ++ m)) findings
          mapM_ (\p -> hPutStrLn stderr ("layer: " ++ p ++ " is a committed version from the store, and std/layer-identities.tsv has no row for its hash: its layer is not known")) (Layers.lrPinned r)
        else unless (null findings) $ do
          mapM_ (\m -> Editor.problem report "layer" m Nothing) findings
          hPutStrLn stderr (intercalate "\n" (map ("error: " ++) findings))
          exitFailure
    _ -> pure ()

-- rewrite references through `Local = target.` aliases whose target the
-- merged program DEFINES: structs (the original case), and -- for the
-- .fpr sketch tier -- types, constructors and values re-exported from a
-- spliced module (`MQuit = MV.MQuit.`, `STick = MV.STick.`).  Renames
-- expressions, PATTERNS (a case arm `ETick -> ...` is a PCon), and written
-- types; alias chains resolve transitively (bounded).  Alias names are
-- capitalized by grammar, locals lowercase, so shadowing cannot occur.
aliasStructRefs :: [STop] -> [STop]
aliasStructRefs tops
  | M.null amap && M.null builtinTys = tops
  | otherwise = map top tops
  where
    -- the builtin linear Vector (core/prelude.fpr `VectorLin 1 a`): `Vector 1 a`
    -- names it, and so does plain `Vector a` while it is Vector's only form
    -- (Frontend.LinearForms, D1 (b)).  Types only: `Vector.Lin.push` is a prim.
    builtinTys = M.fromList [("Vector 1", "VectorLin")] -- plain Vector is the persistent one
    tyName n = M.findWithDefault (ren n) n builtinTys
    structNames = S.fromList [n | TStruct n _ _ <- tops]
    defined = S.union structNames (S.fromList (topNames tops))
    -- `Map 1 = MapLin.` (a type's linear form, Frontend.LinearForms): the
    -- target is a builtin type, defined by no top
    amap = M.fromList [(t, tgt) | TAlias t tgt <- tops, S.member tgt defined || " 1" `isSuffixOf` t]
    ren = renFuel (8 :: Int)
    renFuel 0 v = v
    renFuel fuel v = case M.lookup v amap of
      Just tgt -> renFuel (fuel - 1) tgt
      Nothing -> case break (== '.') v of
        (h, '.' : rest) | Just tgt <- M.lookup h amap -> renFuel (fuel - 1) (tgt ++ "." ++ rest)
        _ -> v
    rp = \case
      PCon c ps -> PCon (ren c) (map rp ps)
      PTup ps -> PTup (map rp ps)
      o -> o
    rt = renameTypeNames tyName
    re bs = transformEP (\_ e -> case e of SVar v -> SVar (ren v); _ -> e) rp bs
    top = \case
      TBind n ps g b ->
        let (bs, g') = renGuards re rp (S.fromList (concatMap patVars ps)) g
         in TBind n (map rp ps) g' (re bs b)
      TEval e -> TEval (re S.empty e)
      TStruct n sigs fs -> TStruct n sigs [(f, re S.empty e) | (f, e) <- fs]
      TSig n (ps, r) pcs -> TSig n (map rt ps, rt r) pcs
      -- Declared types too: the linearity check reads off a type's fields what it
      -- holds, and a field left as `Vector 1 Int` named no type that owns anything.
      TType n linear ps cs -> TType n linear ps [(c, map rt ts) | (c, ts) <- cs]
      TShape n fs -> TShape n [(f, rt t) | (f, t) <- fs]
      TSigDef n fs -> TSigDef n [(f, rt <$> t) | (f, t) <- fs]
      TRefine n v t p -> TRefine n v (rt t) p
      TCoeffect n t -> TCoeffect n (rt t)
      TEffect n ops -> TEffect n [(op, rt t) | (op, t) <- ops]
      other -> other
