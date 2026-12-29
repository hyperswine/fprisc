{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE TupleSections #-}

-- Modules.hs — content-addressed file modules for FPRISC.
--
--     MyMod = use "MyMod#4f2a91cc0d9e33b7".
--
--     x   = MyMod.x.
--     res = MyMod.f "hi".
--     T   = MyMod.T.        # alias the type (constructors + patterns too)
--
-- Every .fpr file IS a module.  Its identity is the FNV-1a-64 hash of the
-- AST it parses to, with each of ITS OWN `use` specs pin-normalized to the
-- resolved dependency hash first — so the hash is a Merkle root over the
-- whole dependency tree: pin one hash and you have pinned the exact code
-- of everything below it.  Whitespace and comments don't change identity;
-- code does.
--
-- Splicing is COMPILE TIME and purely name-based: a module's top-level
-- names are qualified to `name@hash`, references through the alias
-- (`MyMod.f`) rewrite to the qualified name, and the qualified tops are
-- concatenated into the one flat program the rest of the pipeline already
-- compiles.  Two different hashes of "the same" module therefore coexist
-- in one image with zero ceremony — immutable versioning falls out of the
-- naming scheme rather than being a feature.
--
-- The alias itself is a first-class value: `MyMod` in expression position
-- is the module's hash as a String.  Together with the emitted module
-- table (hash × export name → function object; see Codegen/mod.c) that is
-- the local half of FPRLive remote calling: `Mod.fn MyMod "f"` resolves
-- the same (hash, name) pair a remote node would ship over the wire.
module Modules
  ( loadProgram, loadProgramReporting, Watch (..),
    LoadResult (..),
    coreNames,
    ModExport (..),
    ModUnit (..),
    GraphNode (..),
    loadModule,
    hashAST,
    positionalHashAST,
    legacyHashAST,
    legacyPinMessage,
    specParts,
    specFile,
    solUnits,
  )
where

import Control.Monad (foldM, forM, when)
import Data.Bits (xor)
import Data.Char (ord)
import Data.IORef
import Data.List (foldl', intercalate, isInfixOf, isPrefixOf, isSuffixOf)
import Data.Maybe (isNothing)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Word (Word64)
import Blake3 (PinForm (..), moduleHashHex, pinForm, showModuleHash, storeBlobName)
import Core.Syntax (Name, isTypeName)
import Diagnostic.Syntax (Called (..))
import Frontend.Syntax
import Frontend.LinearForms (localForms, resolveForms, unmarkLinear)
import Frontend.Normalize (solSource)
import Frontend.Paths (costPath)
import Frontend.ProjectProfile (programFor)
import System.IO.Unsafe (unsafePerformIO)
import Frontend.Traverse (bindingScope, identityTops, stripBodyPosTops)
import Frontend.Diagnostics (Anchors, Sources, bindAnchors)
import Numeric (showHex)
import Home (beyondImporter, fprHome, underHome)
import Diagnostic.Suggest (closestModule)
import StdDeprecations
import System.Directory (canonicalizePath, doesFileExist)
import System.FilePath (makeRelative, takeFileName, takeDirectory, (</>))
import System.IO (hPutStrLn, stderr)
import Text.Megaparsec (parse)
import Frontend.Diagnostics (renderParseFailure)

-- one remote-callable export: hash, surface name, qualified program name
data ModExport = ModExport
  { meHash :: String,
    meName :: String,
    meQual :: String,
    meArity :: Int,
    meInterface :: String -- checked export stamp; empty means not reload-certified
  }
  deriving (Show)

data LoadResult = LoadResult
  { lrTops :: [STop], -- the merged, qualified, alias-resolved program
    lrExports :: [ModExport], -- every module top-level bind (0-ary included;
                              -- Codegen's modtab filters to arity >= 1)
    lrNotes :: [String], -- unpinned-use resolutions worth printing
    -- separate compilation: each dep module as its own unit --
    -- (unit hash, its RENAMED tops), plus the root's renamed tops and
    -- the root's own Merkle hash (over pin-normalized uses, like any
    -- module's).  lrTops == prelude ++ concat units ++ root, unchanged.
    lrUnits :: [(String, [STop])],
    lrRootTops :: [STop],
    lrRootHash :: String,
    lrAnchors :: Anchors, -- QUALIFIED bind name -> (file, line) across
                          -- every spliced unit (spans step 1: the error
                          -- sinks anchor "in NAME:" messages with this)
    lrRootAliases :: [(Name, String)], -- checked library identity, not a diagnostic
    lrCalled :: Called, -- how a diagnostic names what other modules define
    lrSources :: Sources, -- unit file -> source (spans steps 2-3: the
                          -- locator scans ranges / resolves offsets)
    -- the RESOLVED import graph: the root first, then every loaded file.
    -- The std layer gate (Layers.hs) walks it, so what it judges is what
    -- resolution found (a store blob, the installed std, a package), not
    -- what an import line looks like.
    lrGraph :: (GraphNode, [GraphNode])
  }

-- One loaded file and the modules its `use` lines resolved to.
data GraphNode = GraphNode
  { gnPath :: FilePath, -- canonical, except a root that is not on disk
    gnHash :: String, -- "" for the root
    gnUses :: [(Int, String, String)] -- (line, 0 when unknown; the spec as written; the resolved module's hash)
  }

-- The uses of one file's tops against its resolved aliases; the line is
-- the first `ALIAS = use "SPEC"` line of the source.
graphUses :: String -> [STop] -> [(Name, String)] -> [(Int, String, String)]
graphUses src tops aliases =
  [ (lineOf a spec, spec, h) | TUse a spec <- tops, Just h <- [lookup a aliases] ]
  where
    numbered = zip [1 :: Int ..] (lines src)
    lineOf a spec =
      let quoted = "use \"" ++ spec ++ "\""
          hit l = let t = dropWhile (== ' ') l in (a ++ " ") `isPrefixOf` t || (a ++ "=") `isPrefixOf` t
       in case [n | (n, l) <- numbered, quoted `isInfixOf` l, hit l] ++ [n | (n, l) <- numbered, quoted `isInfixOf` l] of
            n : _ -> n
            [] -> 0

--------------------------------------------------------------------------------
-- Hashing
--------------------------------------------------------------------------------

-- The module hash: BLAKE3 over the printed AST, its first 128 bits as 32
-- hex digits (Blake3.moduleHashHex; written `b3:` and the digits).
hashAST :: [STop] -> String
hashAST = moduleHashHex . printedAST

-- The two module hashes before it, kept only so `fpr repin` can recognise
-- old pins. Both are over a printout that still held source offsets
-- (positionalAST), so a comment could change them.
--   positionalHashAST: 0.19 to 0.23, BLAKE3, written as today's (`b3:`)
--   legacyHashAST:     before that, FNV-1a-64, 16 hex digits
positionalHashAST :: [STop] -> String
positionalHashAST = moduleHashHex . positionalAST

legacyHashAST :: [STop] -> String
legacyHashAST tops = pad (showHex h "")
  where
    h = foldl' step 0xcbf29ce484222325 (positionalAST tops) :: Word64
    step acc c = (acc `xor` fromIntegral (ord c)) * 0x100000001b3
    pad x = replicate (16 - length x) '0' ++ x

-- What a module hash is taken over: neither the parser's marks nor the names
-- it makes from source offsets (Frontend.Traverse.identityTops), so comments
-- and layout, and better diagnostic positions, do not change a pinned hash.
printedAST :: [STop] -> String
printedAST = printTops . identityTops

-- The printout up to 0.23. It must not change: `fpr repin` finds the module
-- an old pin names by recomputing the pin.
positionalAST :: [STop] -> String
positionalAST = printTops . stripBodyPosTops

printTops :: [STop] -> String
printTops tops = "[" ++ intercalate "," (map stable tops) ++ "]"
  where
    -- precondition-free sigs print in the pre-contract shape so
    -- existing pinned module hashes stay valid (the AST is the same
    -- module; only the constructor grew a field)
    stable (TSig n tys pres) | all isNothing pres = "TSig " ++ show n ++ " " ++ show tys
    stable t = show t

-- An old pin is refused, with the command that rewrites it.
legacyPinMessage :: String
legacyPinMessage =
  "module hashes are BLAKE3 since 1.0 (`#b3:` and 32 hex digits); the 16-digit FNV-1a form is refused. "
    ++ "Re-pin the tree (every pin, .fpr/store, .fpr/versions.db) from the directory that holds .fpr:\n  fpr repin"

-- The positional hash is written as today's, so a mismatch can only suggest it.
oldPinHint :: String
oldPinHint = "A pin made by fpr 0.23 or earlier may name this same code: its hash could depend on comments and layout. `fpr repin` moves those"

qualify :: String -> Name -> Name
qualify h n = n ++ "@" ++ h

--------------------------------------------------------------------------------
-- Loading (IO): resolve, parse, hash, recurse
--------------------------------------------------------------------------------

-- hashes of the loaded units that are Sol scripts: they have the `effects`
-- feature without a profile line (Effects.fileHasEffects)
{-# NOINLINE solUnits #-}
solUnits :: IORef (S.Set String)
solUnits = unsafePerformIO (newIORef S.empty)

data ModUnit = ModUnit
  { muHash :: String,
    muTops :: [STop], -- as parsed (uses pin-normalized, not yet qualified)
    muAliases :: [(Name, String)], -- import alias -> dep hash
    muNotes :: [String], -- unpinned-use notes from this unit's uses
    muAnchors :: Anchors, -- bind name -> (file, line), pre-qualification
    muSrc :: (FilePath, String) -- the unit's source (the locator scans it)
  }

-- "Name", "Name#hash", "dir/Name", "Name.fpr#hash" — resolved relative
-- to the importing file's directory.
specParts :: String -> (String, String)
specParts spec = let (n, h) = break (== '#') spec in (n, drop 1 h)

specFile :: FilePath -> String -> FilePath
specFile baseDir name =
  let f = if ".fpr" `isSuffixOf` name then name else name ++ ".fpr"
   in if take 1 f == "/" then f else baseDir </> f

-- Load the transitive closure below a root file's tops.  State:
--   cache  : canonical path -> ModUnit (parse/hash once)
--   stack  : in-progress canonical paths (cycle detection)
-- What the loader tells its caller while it runs.
data Watch = Watch
  { -- The editor needs the selected path per import, even on a failed check.
    -- Cache membership is insufficient: we also parse rejected working copies.
    onImport :: FilePath -> String -> Maybe (FilePath, String, FilePath) -> IO (),
    onNote :: String -> IO () -- one line for the person running the tool
  }

noImports :: (String -> IO ()) -> Watch
noImports = Watch (\_ _ _ -> pure ())

loadDeps ::
  Watch ->
  FilePath ->
  IORef (M.Map FilePath ModUnit) ->
  [FilePath] ->
  FilePath ->
  [STop] ->
  IO (Either String ([(Name, String)], [String]))
loadDeps watch importer cache stack dir tops = do
  let uses = [(a, s) | TUse a s <- tops]
  r <- foldM step (Right ([], [])) uses
  pure (fmap (\(as, ns) -> (reverse as, reverse ns)) r)
  where
    step (Left e) _ = pure (Left e)
    step (Right acc) pair@(_, spec) = do
      result <- resolve acc pair
      onImport watch importer spec (case result of
        Left _ -> Nothing
        Right ((mu, candidate), _) -> Just (fst (muSrc mu), showModuleHash (muHash mu), candidate))
      pure (snd <$> result)
    resolve (as, ns) (alias, spec) = do
      let (nm0, wantRaw) = specParts spec
          wantHash = case pinForm wantRaw of PinB3 x -> x; _ -> wantRaw
      -- D11: a removed std module is an error naming its replacement, never
      -- an alias.  A pinned use still resolves by hash (the .fpr store).
      case removedStdModuleMessage nm0 of
        Just msg | null wantHash -> pure (Left msg)
        _ | not (null wantRaw), PinLegacy old <- pinForm wantRaw ->
              pure (Left ("use: " ++ alias ++ " = use \"" ++ spec ++ "\" (under " ++ dir ++ ") pins #" ++ old ++ ", a pre-1.0 module hash: " ++ legacyPinMessage))
          | not (null wantRaw), PinBad bad <- pinForm wantRaw ->
              pure (Left ("use: " ++ alias ++ " = use \"" ++ spec ++ "\": #" ++ bad ++ " is not a module hash (a pin is `#b3:` and 32 hex digits)"))
        _ -> do
          let nm = nm0
              path0 = specFile dir nm
          -- importer-relative first, as always; a miss then looks under the
          -- toolchain's home and the installed packages (Home.hs), so a program
          -- OUTSIDE the tree can say `use "std/mvu"` and find the installed
          -- std.  The error names the places, because "no such module file" with one path was
          -- exactly the message that used to send people cd-ing around.
          here <- doesFileExist path0
          hit <- if here then pure Nothing else beyondImporter dir nm
          let path = maybe path0 id hit
          r00 <- loadObserved watch cache stack path
          -- A module in none of those places may be a misspelt one: the one
          -- file with a near name in the same folder, beside the importer or
          -- under the toolchain's home, is offered. The sentence comes after
          -- the path, which the editor reads out of this message
          -- (lsp/server/compiler-check.js).
          r0 <- case (r00, hit, here) of
                (Left _, Nothing, False) -> do
                  home <- fprHome
                  guess <- closestModule [dir, home] [".fpr"] nm
                  pure (Left ("use: no such module file: " ++ path0 ++ "  (nor in .fpr/deps, nor " ++ specFile "$FPR_HOME" nm ++ ")"
                    ++ maybe "" (\x -> ". Did you mean \"" ++ x ++ "\"?") guess))
                _ -> pure r00
          -- the committed-version fallback: a pinned use whose scratch file
          -- is missing OR has drifted from the pin resolves from the local
          -- .fpr store (fpr commit's content blobs) — the scratch file is a
          -- working copy, the store entry is the identity.
          r <- case r0 of
            Right mu | null wantHash || muHash mu == wantHash -> pure r0
            _ | not (null wantHash) -> do
              -- the store: this tree's first, the toolchain home's second
              -- (an installed fpr carries the versions its std was released with)
              let sp0 = ".fpr/store/" ++ storeBlobName wantHash
              local <- doesFileExist sp0
              homeStore <- if local then pure Nothing else underHome sp0
              let sp = maybe sp0 id homeStore
                  inStore = local || homeStore /= Nothing
              if not inStore
                then pure r0
                else do
                  rs <- loadObserved watch cache stack sp
                  case rs of
                    Right ms | muHash ms == wantHash -> do
                      onNote watch ("use: " ++ nm ++ "#b3:" ++ take 8 wantHash ++ "… resolved from .fpr store (committed version)")
                      pure rs
                    -- only the stored copy is there, under a name that is
                    -- no longer its hash: say so, not "no such module file"
                    Right ms | Left _ <- r0 ->
                      pure (Left ("use: the stored copy of " ++ nm ++ ", " ++ sp ++ ", now has the hash #" ++ showModuleHash (muHash ms) ++ ". " ++ oldPinHint))
                    _ -> pure r0
            _ -> pure r0
          pure $ case r of
            Left e -> Left e
            Right mu
              -- packaging rule: blanket `unsafe module.` is CORE-ONLY.  A
              -- module used under a std.* name must carry per-function
              -- unsafe signatures (the strict mode) -- blanket-unsafe
              -- library code can only ship as core.*.
              | "std/" `isInfixOf` nm || "std." `isPrefixOf` nm,
                or [ True | TSig "$module" _ pres <- muTops mu,
                            any (\p -> (fst <$> p) == Just "$unsafe") pres ] ->
                  Left
                    ( "use: " ++ nm ++ " declares blanket `unsafe module.` -- "
                        ++ "std.* modules must mark unsafe per function "
                        ++ "(blanket unsafe is core-only); "
                        ++ "eliminate the unsafes or package it as core.*"
                    )
              | not (null wantHash) && muHash mu /= wantHash ->
                  Left
                    ( "use: hash mismatch for " ++ nm
                        ++ ":\n  pinned  #" ++ showModuleHash wantHash
                        ++ "\n  on disk #" ++ showModuleHash (muHash mu)
                        ++ "\n(the module's AST changed since it was pinned; `fpr commit` the module to make the pin resolvable from the store. "
                        ++ oldPinHint ++ ")"
                    )
              | otherwise ->
                  let note =
                        [ "use: " ++ alias ++ " resolves to \"" ++ nm ++ "#" ++ showModuleHash (muHash mu)
                            ++ "\"  (pin it to freeze this exact code)"
                          | null wantHash
                        ]
                   in Right ((mu, path), ((alias, muHash mu) : as, note ++ ns))

loadModule ::
  IORef (M.Map FilePath ModUnit) ->
  [FilePath] ->
  FilePath ->
  IO (Either String ModUnit)
loadModule = loadObserved (noImports (hPutStrLn stderr))

loadObserved :: Watch -> IORef (M.Map FilePath ModUnit) -> [FilePath] -> FilePath -> IO (Either String ModUnit)
loadObserved watch cache stack path0 = do
  ok <- doesFileExist path0
  if not ok
    then pure (Left ("use: no such module file: " ++ path0))
    else do
      path <- canonicalizePath path0
      if path `elem` stack
        then do
          let loop = path : reverse (takeWhile (/= path) stack) ++ [path]
              names = map (makeRelative (takeDirectory path)) loop
          pure (Left ("I can't load `" ++ takeFileName path ++ "` because its imports form a cycle: " ++ intercalate " → " names))
        else do
          c <- readIORef cache
          case M.lookup path c of
            Just mu -> pure (Right mu)
            Nothing -> do
              src <- readFile path
              grammar <- programFor path
              case parse grammar path src of
                Left e -> pure (Left ("use: module " ++ path ++ " does not parse:\n" ++ renderParseFailure path src e))
                Right tops -> do
                  r <- loadDeps watch path cache (path : stack) (takeDirectory path) tops
                  case r of
                    Left e -> pure (Left e)
                    Right (aliases, notes) -> do
                      -- pin-normalize this module's own uses before hashing:
                      -- the hash is a Merkle root over the dependency tree
                      let pinned = [pinUse aliases t | t <- tops]
                          h = hashAST pinned
                          mu = ModUnit h tops aliases notes (bindAnchors path src tops) (path, src)
                      modifyIORef' cache (M.insert path mu)
                      when (solSource path) $ modifyIORef' solUnits (S.insert h)
                      pure (Right mu)
  where
    pinUse aliases (TUse a spec) =
      let (nm, _) = specParts spec
          hs = maybe "?" id (lookup a aliases)
       in TUse a (nm ++ "#" ++ hs)
    pinUse _ t = t

--------------------------------------------------------------------------------
-- Renaming: qualify a module's namespace, rewrite alias references
--------------------------------------------------------------------------------

data REnv = REnv
  { reSelf :: Name -> Maybe Name, -- this unit's top-level names -> qualified
    reAliases :: M.Map Name String, -- import alias -> dep hash
    reAliasSubst :: M.Map Name Name, -- T = MyMod.T style name aliases
    -- struct names, for dotted-field resolution: a struct qualifies as
    -- `Rand@hash` and expands to `Rand@hash.next`, so a reference
    -- `Rand.next` (self) / `M.Rand.next` (through an alias) / `R.next`
    -- (through `R = M.Rand.`) must qualify the HEAD only -- unlike plain
    -- module members, where the whole name qualifies.
    reSelfStructs :: S.Set Name, -- this unit's own struct tops
    reDepStructs :: M.Map Name (S.Set Name), -- import alias -> dep's struct tops
    reDepSelfNames :: M.Map Name (S.Set Name) -- import alias -> dep's own defined names
  }

-- resolve one name occurrence (non-binding position).
-- conPos: constructor/type position (bare alias does NOT become a hash there).
refName :: REnv -> Bool -> S.Set Name -> Name -> Either Name String
refName env conPos bound nm0
  | S.member nm0 bound = Left nm0
  | otherwise = go (chase (0 :: Int) nm0)
  where
    chase k n
      | k > 32 = n -- alias cycle: give up, let it fail downstream
      | Just t <- M.lookup n (reAliasSubst env) = chase (k + 1) t
      -- `R = M.Rand.` then `R.next`: substitute the HEAD of a dotted
      -- name through the alias, then resolve the result normally
      | (h, '.' : rest) <- break (== '.') n,
        Just t <- M.lookup h (reAliasSubst env) =
          chase (k + 1) (t ++ "." ++ rest)
      | otherwise = n
    go nm
      | not conPos, Just h <- M.lookup nm (reAliases env) = Right h -- bare alias = hash string
      | (a, '.' : rest0) <- break (== '.') nm,
        Just h <- M.lookup a (reAliases env) =
          let rest = rest0
           in case break (== '.') rest of
            -- `M.Rand.next` where Rand is a struct in M: the struct name
            -- qualifies, the field stays -- `Rand@hash.next` is the flat
            -- global expandStructs creates
            (s, '.' : fld)
              | S.member s (M.findWithDefault S.empty a (reDepStructs env)) ->
                  Left (qualify h s ++ "." ++ fld)
            -- A String import extends the primitive namespace. An explicit
            -- module member still wins, including a user-defined String.at.
            _ | a == "String", rest `elem` ["len","at","sub","fromCode","cat","parse"],
                S.notMember rest (M.findWithDefault S.empty a (reDepSelfNames env)) ->
                  Left nm
              | rest `elem` coreNames,
                S.notMember rest (M.findWithDefault S.empty a (reDepSelfNames env)) ->
                  Left rest
              | otherwise -> Left (qualify h rest)
      | Just q <- reSelf env nm = Left q
      -- `Rand.next` inside the module that declares struct Rand: the
      -- head qualifies to this unit's hash, the field stays
      | (s, '.' : fld) <- break (== '.') nm,
        S.member s (reSelfStructs env),
        Just qs <- reSelf env s =
          Left (qs ++ "." ++ fld)
      | otherwise = Left nm

-- Core's own, which a program may also write behind a module's name (`O.Some`): they
-- were std/option's and std/result's once.
coreNames :: [Name]
coreNames = ["Option", "None", "Some", "Result", "Ok", "Err"]

refVar :: REnv -> S.Set Name -> Name -> SExpr
refVar env bound nm = case refName env False bound nm of
  Left n -> SVar n
  Right h -> SStrI [SegStr h]

refCon :: REnv -> S.Set Name -> Name -> Name
refCon env bound nm = case refName env True bound nm of
  Left n -> n
  Right h -> h -- unreachable: conPos never yields a hash

--------------------------------------------------------------------------------

renameTops :: REnv -> String -> [STop] -> [STop]
renameTops env qh tops = concatMap top tops
  where
    qual n = case qh of "" -> n; h -> qualify h n
    -- A signature with no definition is a FOREIGN declaration: the name
    -- is the HAL's (an fpr_g_ symbol some C file defines), global by
    -- nature, so it is never qualified with this module's hash.
    defined = S.fromList [n | TBind n _ _ _ <- tops]
    qualSig n = if n == "$module" || S.member n defined then qual n else n
    top = \case
      TUse {} -> [] -- consumed by the loader
      TAlias {} -> [] -- folded into reAliasSubst
      TSkip -> []
      -- A named record type is qualified like every other type name: a
      -- reference through an alias (`UI.Stack`) qualifies to `Stack@hash`,
      -- so the declaration must carry the same name or the checker's alias
      -- table never unfolds it (and two modules' `Stack`s would collide).
      -- The record itself stays structural: the name only abbreviates it.
      TShape n fs -> [TShape (qual n) [(f, ty t) | (f, t) <- fs]]
      TSig n (as, r) pres -> [TSig (qualSig n) (map ty as, ty r) (map renamePre pres)]
      TType n lin ps cons ->
        [TType (qual n) lin ps [(qual c, map ty ts) | (c, ts) <- cons]]
      TSigDef n fs -> [TSigDef (qual n) [(f, fmap ty mt) | (f, mt) <- fs]]
      -- the predicate names only its own binder, so it needs no renaming
      TRefine n v t p -> [TRefine (qual n) v (ty t) p]
      TCoeffect n t -> [TCoeffect (qual n) (ty t)]
      TEffect n ops -> [TEffect (qual n) [(op, ty t) | (op, t) <- ops]]
      TOpClass n cs -> [TOpClass (qual n) cs]
      TCoType n -> [TCoType (qual n)]
      -- NOTE: structs are expanded to flat globals + a record BEFORE
      -- module qualification (see loadProgram), so renameTops should not
      -- see a TStruct. Kept total for safety.
      TStruct n sigs fs -> [TStruct (qual n) (map (refCon env S.empty) sigs) [(f, expr S.empty e) | (f, e) <- fs]]
      TBind n pats g body ->
        let (pats', bound) = pats1 S.empty pats
            (g', bound') =
              foldl'
                ( \(acc, b) gd -> case gd of
                    GBool e -> (acc ++ [GBool (expr b e)], b)
                    GPat p e ->
                      let e' = expr b e
                          (p', b2) = pat b p
                       in (acc ++ [GPat p' e'], b2)
                )
                ([], bound)
                g
         in [TBind (qual n) pats' g' (expr bound' body)]

    renamePre = \case
      Just (k, SVar c) | k `elem` ["$coeffect", "$effect"] -> Just (k, SVar (refCon env S.empty c))
      Just (k, STup [idx, SVar c]) | k `elem` ["$paramCoeffect", "$paramEffect"] ->
        Just (k, STup [idx, SVar (refCon env S.empty c)])
      other -> other

    ty = \case
      TCon n ts -> TCon (refCon env S.empty n) (map ty ts)
      TTup ts -> TTup (map ty ts)
      TArrT a b -> TArrT (ty a) (ty b)
      TVApp n ts -> TVApp n (map ty ts)
      TRecT fs tl -> TRecT [(f, ty t) | (f, t) <- fs] tl
      t -> t

    pats1 bound = foldl' (\(ps, b) p -> let (p', b') = pat b p in (ps ++ [p'], b')) ([], bound)

    pat bound = \case
      PVar n -> (PVar n, S.insert n bound)
      PWild -> (PWild, bound)
      PInt i -> (PInt i, bound)
      PStr s -> (PStr s, bound)
      PCon c ps -> let (ps', b') = pats1 bound ps in (PCon (refCon env bound c) ps', b')
      PTup ps -> let (ps', b') = pats1 bound ps in (PTup ps', b')
      PRec fs -> (PRec fs, foldr S.insert bound fs)
      PSig n sg -> (PSig n sg, S.insert n bound)

    expr bound = \case
      SMark o e -> SMark o (expr bound e)
      SVar n
        | isTypeName n -> refVar env bound n
        | otherwise -> if S.member n bound then SVar n else refVar env bound n
      SInt i -> SInt i
      SStrI segs -> SStrI (map seg segs)
      -- A module's @Msg / @Model.field literal refers to its own type,
      -- exactly as an ordinary type occurrence does. Qualify the type head
      -- before expandPathLits looks it up; preserve ordinary path strings.
      SApp (SVar "Path") (SStrI [SegStr p])
        | (root, fields) <- break (== '.') p,
          isTypeName root,
          Just qualified <- reSelf env root ->
            SApp (SVar "Path") (SStrI [SegStr (qualified ++ fields)])
        -- `@Store.Query.mailbox`, `@Store.Model.field`: the type of a `use`d module
        | (alias, '.' : rest) <- break (== '.') p,
          (named, fields) <- break (== '.') rest,
          isTypeName named,
          M.member alias (reAliases env),
          qualified <- refCon env S.empty (alias ++ "." ++ named) ->
            SApp (SVar "Path") (SStrI [SegStr (qualified ++ fields)])
        -- `@f.cost`, `@M.f.cost`: a top-level function, whatever a local is called
        | Just (f, fields) <- costPath p, SVar named <- refVar env S.empty f ->
            SApp (SVar "Path") (SStrI [SegStr (intercalate "." (named : "cost" : fields))])
      SApp f a -> SApp (expr bound f) (expr bound a)
      SLam ps b -> SLam ps (expr (foldr S.insert bound ps) b)
      SBlock ss e ->
        let (ss', bound') = stmts bound ss in SBlock ss' (expr bound' e)
      SCase s arms ->
        SCase (expr bound s) [let (p', b') = pat bound p in (p', expr b' e) | (p, e) <- arms]
      SBin o a b -> SBin o (expr bound a) (expr bound b)
      SUnary o a -> SUnary o (expr bound a)
      SProj e fs -> SProj (expr bound e) fs
      SRec fs -> SRec [(f, expr bound e) | (f, e) <- fs]
      SUpd m as -> SUpd (expr bound m) [(p, expr bound e) | (p, e) <- as]
      STup es -> STup (map (expr bound) es)
      SList es -> SList (map (expr bound) es)
      SGet c -> SGet (refCon env S.empty c)
      SWith m p c b -> SWith m (expr bound p) (refCon env S.empty c) (expr bound b)
      SPerform fwd ef op as -> SPerform fwd (refCon env S.empty ef) op (map (expr bound) as)
      SHandle arms b ->
        SHandle
          [ let (ps', b') = pats1 bound (shPats arm)
             in SHandlerArm (refCon env S.empty (shEffect arm)) (shOp arm) ps' (expr b' (shBody arm))
            | arm <- arms
          ]
          (expr bound b)
      SExit x -> SExit (expr bound x)
      SStage l b -> SStage (expr bound l) (expr bound b)
      SDelay x -> SDelay (expr bound x)
      SForce x -> SForce (expr bound x)
      where
        seg (SegExpr e) = SegExpr (expr bound e)
        seg s = s

    stmts bound [] = ([], bound)
    stmts bound (SBind n ps e : rest) =
      let (rest', bound') = stmts (S.insert n bound) rest
       in (SBind n ps (expr (bindingScope bound n ps e) e) : rest', bound')
    stmts bound (SBindPat p e : rest) =
      let e' = expr bound e
          (p', bound1) = pat bound p
          (rest', bound') = stmts bound1 rest
       in (SBindPat p' e' : rest', bound')
    stmts bound (SUnit e : rest) =
      let e' = expr bound e
          (rest', bound') = stmts bound rest
       in (SUnit e' : rest', bound')

--------------------------------------------------------------------------------
-- The whole program
--------------------------------------------------------------------------------

-- loadProgram preludeTops rootPath rootTops:
--   * loads the transitive module closure below rootTops,
--   * qualifies each module's namespace by its hash and splices everything
--     (prelude + modules + root) into one flat [STop],
--   * returns module-table exports and unpinned-use notes.
loadProgram :: [STop] -> FilePath -> [STop] -> IO (Either String LoadResult)
loadProgram = loadProgramReporting (noImports (const (pure ()))) (const (pure ()))

loadProgramReporting :: Watch -> ((GraphNode, [GraphNode]) -> IO ()) -> [STop] -> FilePath -> [STop] -> IO (Either String LoadResult)
loadProgramReporting watch checkGraph preludeTops0 rootPath rootTops0 = do
  cache <- newIORef M.empty
  r <- loadDeps watch rootPath cache [] (takeDirectory rootPath) rootTops0
  case r of
    Left e -> pure (Left e)
    Right (rootAliases, notes) -> do
      -- every loaded module, once per hash. The cache is keyed by path, and
      -- one content can be reached by two (a pinned use that resolves from
      -- the .fpr store while another importer finds the same content in the
      -- working file): splicing both would define every name of it twice.
      loaded <- M.elems <$> readIORef cache
      rootOnDisk <- doesFileExist rootPath
      rootSrc <- if rootOnDisk then readFile rootPath else pure ""
      rootCanon <- if rootOnDisk then canonicalizePath rootPath else pure rootPath
      let graph =
            ( GraphNode rootCanon "" (graphUses rootSrc rootTops0 rootAliases),
              [GraphNode (fst (muSrc mu)) (muHash mu) (graphUses (snd (muSrc mu)) (muTops mu) (muAliases mu)) | mu <- loaded]
            )
      -- Check the resolved graph before interpreting imported types against
      -- this profile's prelude. Forbidden modules can need unavailable forms.
      checkGraph graph
      let units0 = M.elems (M.fromListWith (\_ first -> first) [(muHash mu, mu) | mu <- loaded])
      -- use-site linearity: each module's own `T 1` forms (Frontend.LinearForms)
      let localed = do
            p <- either (\e -> Left ("prelude: " ++ e)) Right (localForms preludeTops0)
            rt <- either (\e -> Left (rootPath ++ ": " ++ e)) Right (localForms rootTops0)
            us <- mapM (\mu -> either (\e -> Left (fst (muSrc mu) ++ ": " ++ e)) (\ts -> Right mu {muTops = ts}) (localForms (muTops mu))) units0
            pure (p, rt, us)
      case localed of
        Left e -> pure (Left e)
        Right (preludeTops, rootTops, units) -> loadProgramWith graph preludeTops rootTops units rootAliases notes
  where
    loadProgramWith graph preludeTops rootTops units rootAliases notes = do
      -- (unpinned-use pin hints stay silent for nested modules)
      let unitSelfNames =
            M.fromList [(muHash mu, unitDefinedNames (muTops mu)) | mu <- units]
          unitStructs =
            M.fromList
              [(muHash mu, S.fromList [n | TStruct n _ _ <- muTops mu]) | mu <- units]
          unitPairs = [(muHash mu, qualifyUnit unitStructs unitSelfNames mu) | mu <- units]
          unitTops = map snd unitPairs
          depMap m aliases =
            M.fromList [(a, M.findWithDefault S.empty h m) | (a, h) <- aliases]
          rootEnv =
            REnv
              { reSelf = const Nothing, -- root names stay unqualified
                reAliases = M.fromList rootAliases,
                reAliasSubst = M.fromList [(a, b) | TAlias a b <- rootTops],
                reSelfStructs = S.empty, -- root structs keep their names; refs already match
                reDepStructs = depMap unitStructs rootAliases,
                reDepSelfNames = depMap unitSelfNames rootAliases
              }
          root' = renameTops rootEnv "" rootTops
          merged = preludeTops ++ concat unitTops ++ root'
          rootHash = hashAST [pinRoot rootAliases t | t <- rootTops]
          exports =
            [ ModExport (muHash mu) n (qualify (muHash mu) n) (length ps) ""
              | mu <- units,
                TBind n ps _ _ <- muTops mu
            ]
      let unitAnchors =
            M.unions [M.mapKeys (qualify (muHash mu)) (muAnchors mu) | mu <- units]
          unitSources = M.fromList [muSrc mu | mu <- units]
          called = Called
            { calledIn = M.fromList [((importer, h), a) | (importer, as) <- ("", rootAliases) : [(muHash mu, muAliases mu) | mu <- units], (a, h) <- as],
              usedAs = M.fromList [(h, fst (specParts spec)) | node <- uncurry (:) graph, (_, spec, h) <- gnUses node]
            }
      -- use-site linearity: `T 1` naming another module's (or the prelude's) type
      let resolved = do
            let linAliases =
                  M.fromList
                    [ (qualify (muHash mu) a, if S.member t (unitDefinedNames (muTops mu)) then qualify (muHash mu) t else t)
                      | mu <- units,
                        TAlias a t <- muTops mu,
                        Just _ <- [unmarkLinear a]
                    ]
                      `M.union` M.fromList [(a, t) | TAlias a t <- preludeTops ++ rootTops, Just _ <- [unmarkLinear a]]
                res = resolveForms linAliases merged
            merged' <- res merged
            unitPairs' <- mapM (\(h, ts) -> (,) h <$> res ts) unitPairs
            root'' <- res root'
            pure (merged', unitPairs', root'')
      pure $ case resolved of
        Left e -> Left e
        Right (merged', unitPairs', root'') ->
          Right (LoadResult merged' exports notes unitPairs' root'' rootHash unitAnchors rootAliases called unitSources graph)
    pinRoot aliases (TUse a spec) =
      let (nm, _) = specParts spec
          hs = maybe "?" id (lookup a aliases)
       in TUse a (nm ++ "#" ++ hs)
    pinRoot _ t = t
    unitDefinedNames tops =
      S.fromList $
        concat
          [ case t of
              TBind n _ _ _ -> [n]
              TSig n _ _ | n `elem` [b | TBind b _ _ _ <- tops] -> [n] -- a bare signature is foreign: see renameTops
              TSig {} -> []
              TSigDef n _ -> [n]
              TStruct n _ _ -> [n]
              TShape n _ -> [n]
              TType n _ _ cons -> n : map fst cons
              TRefine n _ _ _ -> [n]
              TCoeffect n _ -> [n]
              TEffect n _ -> [n]
              _ -> []
            | t <- tops
          ]
    qualifyUnit unitStructs unitSelfNames mu =
      let selfNames = unitDefinedNames (muTops mu)
          env =
            REnv
              { reSelf = \n -> if S.member n selfNames then Just (qualify (muHash mu) n) else Nothing,
                reAliases = M.fromList (muAliases mu),
                reAliasSubst = M.fromList [(a, b) | TAlias a b <- muTops mu],
                reSelfStructs = S.fromList [n | TStruct n _ _ <- muTops mu],
                reDepStructs =
                  M.fromList
                    [ (a, M.findWithDefault S.empty h unitStructs)
                      | (a, h) <- muAliases mu
                    ],
                reDepSelfNames =
                  M.fromList
                    [ (a, M.findWithDefault S.empty h unitSelfNames)
                      | (a, h) <- muAliases mu
                    ]
              }
       in renameTops env (muHash mu) (muTops mu)
