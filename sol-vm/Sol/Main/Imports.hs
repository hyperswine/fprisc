{-# LANGUAGE LambdaCase #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Sol.Main.Imports — compile-time `use` module expansion and struct/alias
-- reference rewriting.

module Sol.Main.Imports where

import qualified Compiler.Editor as Editor
import Control.Monad (forM, unless, when)
import Data.IORef
import Data.List (isPrefixOf, isSuffixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Effects (fileHasEffects)
import Sol.Cache (ImportStamp, sourceDigest)
import Sol.Diagnostic (diagnostic, verbose)
import Sol.Lang
import Sol.Mod (parseCachedSource, resolveModuleParsedWith)
import System.Exit (exitFailure)
import System.FilePath (takeDirectory, takeExtension)
import System.IO.Unsafe (unsafePerformIO)

-- For every name a spliced module defines: whether that module's file has
-- the `effects` feature. The effects check reads it to find the feature
-- boundary (a file without the feature may not use a name that needs a
-- named effect). One script runs per process, as with the statement
-- results in Sol.Hal.
{-# NOINLINE moduleEffects #-}
moduleEffects :: IORef (M.Map Name Bool)
moduleEffects = unsafePerformIO (newIORef M.empty)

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

expandUsesWith :: Editor.Report -> Int -> String -> (FilePath -> IO Bool) -> IORef (S.Set Name) -> IORef (M.Map String String) -> IORef [ImportStamp] -> String -> FilePath -> [STop] -> IO [STop]
expandUsesWith report 0 _ _ _ _ _ _ _ _ = Editor.problem report "import" "Module nesting too deep" Nothing >> diagnostic "[sol] use: module nesting too deep" >> exitFailure >> pure []
expandUsesWith report depth prefix isTrusted trustRef seenRef stampsRef impExt baseDir tops = do
  let aliases = [(mn, spec) | TUse mn spec <- tops]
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
    case r of
      Left e -> Editor.problem report "import" e Nothing >> diagnostic e >> exitFailure >> pure ([], (mn, mn))
      Right (mpath, h, pinned, mtops0) -> do
        approved <- isTrusted mpath
        msrc <- readIORef srcRef
        stamp <- sourceDigest msrc
        modifyIORef' stampsRef ((prefix ++ mn, mpath, stamp, approved) :)
        when approved $ modifyIORef trustRef (<> S.fromList
          ([prefix ++ mn ++ "." ++ n | TBind n _ _ _ <- mtops0]
           ++ [prefix ++ mn ++ "." ++ n ++ "." ++ f | TStruct n _ fs <- mtops0, (f, _) <- fs]))
        let featured = fileHasEffects mpath mtops0
        modifyIORef' moduleEffects (M.union (M.fromList [(prefix ++ mn ++ "." ++ n, featured) | TBind n _ _ _ <- mtops0]))
        unless pinned $
          verbose ("[sol] use (compile): " ++ spec ++ " resolves to " ++ spec ++ "#b3:" ++ h ++ " (pin this)")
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
            mtops1 <- expandUsesWith report (depth - 1) (prefix ++ mn ++ ".") isTrusted trustRef seenRef stampsRef (takeExtension mpath) (takeDirectory mpath) mtops0
            let defs = [t | t <- mtops1, notEval t]
                own = topNames defs
                -- an .fpr module's references to Core builtins it does not
                -- define stay builtin (resolveCoreBuiltins, Sol.Lang)
                marks = if takeExtension mpath == ".fpr" then coreBuiltinMarks own else M.empty
                rn = M.union (M.fromList [(n, mn ++ "." ++ n) | n <- own]) marks
            pure (renameTops rn defs, (mn, mn))
  let aliasMap = M.fromList (map snd pairs)
  pure (concatMap fst pairs ++ qualifyUses aliasMap tops)
  where
    notEval TEval {} = False
    notEval _ = True

-- rewrite references through `Local = target.` aliases whose target the
-- merged program DEFINES: structs (the original case), and -- for the
-- .fpr sketch tier -- types, constructors and values re-exported from a
-- spliced module (`MQuit = MV.MQuit.`, `STick = MV.STick.`).  Renames
-- expressions, PATTERNS (a case arm `ETick -> ...` is a PCon), and sig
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
    rt = \case
      TCon n as -> TCon (tyName n) (map rt as)
      TTup ts -> TTup (map rt ts)
      TArrT a b -> TArrT (rt a) (rt b)
      o -> o
    re bs = transformEP (\_ e -> case e of SVar v -> SVar (ren v); _ -> e) rp bs
    top = \case
      TBind n ps g b ->
        let (bs, g') = renGuards re rp (S.fromList (concatMap patVars ps)) g
         in TBind n (map rp ps) g' (re bs b)
      TEval e -> TEval (re S.empty e)
      TStruct n sigs fs -> TStruct n sigs [(f, re S.empty e) | (f, e) <- fs]
      TSig n (ps, r) pcs -> TSig n (map rt ps, rt r) pcs
      other -> other
