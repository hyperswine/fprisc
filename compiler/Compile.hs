{-# LANGUAGE LambdaCase #-}
-- Intent: Top-level compiler driver (`compileMain`, `checkedInterface`,
-- `recordedInterface`, `parseFile`). Keeps interface extraction on the same
-- normal checker path as native builds (no alternate inference path;
-- `recordedInterface` skips only the tightening safety lint for immutable
-- committed blobs), and sequences parse -> profile/layer gate -> prelude and
-- foreign merge -> desugar/effects/preconds -> typecheck -> safety ->
-- linearity -> resource bounds -> `emitNative`.
module Compile (compileMain, checkedInterface, recordedInterface, parseFile) where

import Data.Maybe (fromMaybe, isJust)
import System.IO (hPutStrLn, stderr)
import Core.Typed.Callback (CallbackMode (..))
import qualified Compiler.Native.Core as NativeCore
import Compiler.DataLayout (Layouts (..), builtinCons, tidFor, collectCons, collectRawFields, collectI64Fields, collectShapes)
import qualified Compiler.Native.Regions as Regions
import qualified Codegen as Backend (tgtW)
import Control.Monad (forM, forM_, unless, when)
import qualified Data.List as List
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name, withoutAssumptions)
import qualified Compiler.Options as Options
import Compiler.CommandLine
import Core.Identity (Namespace (..))
import Frontend.Syntax
import Frontend.OwnedMapFold (ownedMapFolds)
import Frontend.KeyedListFold (keyedListFolds)
import Frontend.ListRewrites (sharedMaps, snocFolds)
import Frontend.Paths
import Frontend.Linearity
import Frontend.Normalize
import Frontend.Diagnostics
import Diagnostic.Syntax (Diagnostic)
import qualified Diagnostic.Render as Diagnostic
import qualified Compiler.Editor as Editor
import qualified Diagnostic.Remark as Remark
import Infer.Result
import Frontend.Desugar.Typed (prepareChecked, specializeCheckedSource, specializedTops, specializedArities, checkedTransportCatalog, selectUnit, selectSpecialized)
import Infer (inferTopsChecked, aotProf, builtinLinShapes, canonicalTypeWith)
import Infer.Builtins (builtinEnv, receiveLinShapes)
import Infer.Handles (intHandleModule, keepsIntHandles, oldHandleNote, typedHandles, typedPreludePart)
import Infer.State (IProf (..))
import Frontend.Traverse (sFree, patVars)
import Ownership.Shape (LShape, Uses)
import Safety (Measure, measureCheck, checkSafety, safetyMeasures, safetyDiagnostics, safetySuggestions, trustedLibraryPaths)
import Effects (EffectEnv (..), checkEffectsIn, effectDiagnostics, fileHasEffects, lowerCoeffects, usesEffectSurface)
import qualified Resource.NativeBudget as Budget
import qualified Resource.Analysis as Resource
import Manifest (Manifest (..), readManifest)
import Struct (Sigs, Structs, expandStructs, sigTable, structTable)
import Modules (GraphNode (..), LoadResult (..), ModExport (..), hashAST, loadProgram, solUnits)
import Precond (PreInts (..), PreNote (..), PreStatus (..), PreTable, applyPreconds, checkedName, entryNeeded, expandRefined, preInts, refinedCtors, preTable, refinedErrors, refinedTable, refusals, renderNote, validatePre, validatePreUses)
import Home (fprHome, preludeParts, underHome)
import qualified Layers
import System.Environment (getArgs, lookupEnv)
import System.Directory (canonicalizePath)
import StdBridge (runStdCheck)
import System.Exit (exitFailure, exitSuccess)
import Control.Exception (Exception, catch, evaluate, throw)
import Data.IORef (newIORef, readIORef, writeIORef)
import System.FilePath (takeDirectory, makeRelative, takeExtension, takeFileName, (</>))
import GHC.IO.Encoding (setLocaleEncoding, utf8)
import Type.Syntax (Type)
import Compiler.Compile.Support
import Compiler.Compile.Target (validateProfileMatrix)
import Compiler.Compile.Cost (runCostAnalysis)
import Compiler.Compile.Emit (EmitInputs (..), emitNative)

compileMain :: IO ()
compileMain = do
  args <- getArgs
  compileWithArguments (parseCompileArguments args) (const (pure ()))

-- Return interfaces only after the SAME normal checker has accepted the unit.
-- No diagnostic parsing, alternate inference path, argv mutation, or code
-- generation required.
checkedInterface :: FilePath -> IO [(Name, String)]
checkedInterface file = do
  ref <- newIORef []
  let opts = parseCompileArguments ["--check-only", "--lib", file, "/dev/null"]
  compileWithArguments opts (writeIORef ref)
  readIORef ref

-- The interface of an ALREADY COMMITTED version, for `fpr commit`'s
-- signature diff only.  A committed blob is immutable and was admitted by
-- the checker of its day; the safe/unsafe line is a policy lint that
-- tightens between compiler releases (an `unsafe` marker the analysis now
-- proves unnecessary, a recursion that must now be declared), and no
-- edit can bring an immutable blob up to date.  Types, arity and written
-- contracts are still derived by the same normal checker; only the
-- safety lint is skipped.  Nothing here admits the blob into a build:
-- every build still runs the full checker over whatever it links.
recordedInterface :: FilePath -> IO [(Name, String)]
recordedInterface file = do
  ref <- newIORef []
  let opts = parseCompileArguments ["--check-only", "--no-safety", "--lib", file, "/dev/null"]
  compileWithArguments opts (writeIORef ref)
  readIORef ref

-- Helpers

-- Native selection is lazy across root and dependency artifacts. Carry a
-- checked refusal to the driver that owns stderr and the editor report.
newtype NativeSelectionError = NativeSelectionError String deriving Show
instance Exception NativeSelectionError

compileWithArguments :: CompileArguments -> ([(Name, String)] -> IO ()) -> IO ()
compileWithArguments options accepted = do
  let root = case oFiles options of f:_ -> f; _ -> "<input>"
  Editor.run (oEditorJSON options) root $ \report ->
    compileWithReport options accepted report `catch` \(NativeSelectionError reason) -> do
      Editor.problem report "native" reason Nothing
      hPutStrLn stderr ("error: " ++ reason)
      exitFailure

compileWithReport :: CompileArguments -> ([(Name, String)] -> IO ()) -> Editor.Report -> IO ()
compileWithReport opts0 accepted report = do
  setLocaleEncoding utf8
  let checkOnly = oCheckOnly opts0
      isNative = not (checkOnly || oStdCheck opts0)
      budget resource = either (\why -> hPutStrLn stderr ("error: " ++ why) >> exitFailure) pure
        . traverse (Budget.parseLimit resource isNative)
  stackBudget <- budget Budget.Stack (oStackBudget opts0)
  heapBudget <- budget Budget.Heap (oHeapBudget opts0)
  when (oStdCheck opts0) (runStdCheckMode opts0)
  (inp, out, remarkMode) <- parseCliTargets opts0
  configured <- Options.readCompilerOptions
  let configuration = Options.disableInlining (oNoInline opts0) configured
      codegen = Options.codegenOptions configuration
      native = Options.nativeOptions codegen
      diagnostic = Options.diagnosticOptions configuration
      showTimings = Options.diagTimings diagnostic
      timed = phaseTime showTimings
  (rootSrc0, rootTopsParsed) <- timed "parse-root" (parseFileSrcEditorWith (oFeaturesFlag opts0) report inp)
  (declared, profile, refuse) <- resolveProfile report opts0 inp rootTopsParsed
  let system = fromMaybe "bare-metal" (oSystem opts0)
      espHost = oHost opts0 == Just "esp-idf" -- the posix system on an ESP-IDF board (docs/2026-09-23-ESP-IDF.md)
      opts = opts0 {oBuiltin = profile == "builtin", oSol = oSol opts0 || profile == "sol", oNoInline = not (Options.cgInline codegen)}
  validateProfileMatrix opts0 opts profile system espHost checkOnly stackBudget heapBudget refuse
  (preludeParsed, foreignTops, foreignSources, preludeTops) <- loadPreludeAndForeign report showTimings configuration opts
  -- a LIBRARY: the file is compiled as the one import of an empty root,
  -- so every name it defines is qualified by its module hash (no clash
  -- with the program it links into) and nothing requires a `main`
  let (rootSrc, rootTops0) =
        if oLib opts then ("", [TUse "Lib" (takeFileName inp)]) else (rootSrc0, rootTopsParsed)
      solView = oSol opts || takeExtension inp == ".sol"
  rootTops <- validateRootSurface checkOnly opts inp solView rootTops0
  rootTopsLoaded <- applyRootListRewrites codegen (not solView && not (oBuiltin opts) && not (oLib opts)) rootTops
  lr <- timed "load-imports" (loadProgram preludeTops inp rootTopsLoaded)
  solUnitHashes <- readIORef solUnits
  case lr of
    Left e -> Editor.problem report "import" e Nothing >> putStrLn e >> exitFailure
    Right (LoadResult tops0RL exports notes units0L root0L rootHash unitAnchors rootAliases unitSources importGraph) -> do
      mapM_ putStrLn notes
      enforceLayerGate report opts0 profile declared rootTopsParsed importGraph
      -- spans steps 1-3: every "in NAME:" diagnostic below gets the
      -- best available anchor -- a stamped statement offset, the named
      -- token's position, or NAME's definition line (root + prelude
      -- scanned here, spliced units by Modules under qualified names)
      let anchors =
            M.unions
              [ bindAnchors inp rootSrc rootTops0,
                -- a later part's name wins, as in mergePreludeParts
                M.unions (reverse [bindAnchors pp src tops | (pp, (src, tops)) <- preludeParsed]),
                unitAnchors
              ]
          sources =
            M.unions
              [ if oLib opts then M.empty else M.singleton inp rootSrc,
                M.fromList [(pp, src) | (pp, (src, _)) <- preludeParsed],
                foreignSources, unitSources
              ]
          anchored = map (anchorMsg sources anchors)
          anchoredDiagnostics = map (Diagnostic.renderSourceDiagnostic sources anchors)
      Editor.context report sources anchors
      unless (oLib opts) $ do
        checkPreludeNameClashes report inp rootSrc rootTops0 preludeParsed preludeTops units0L
        checkUnknownTypes report inp rootSrc rootTopsParsed tops0RL root0L preludeTops
      (tops0R, root0, units0) <- expandProgramPaths report anchored tops0RL root0L units0L
      checkPrivilegedBuiltins report anchored inp unitAnchors root0 units0
      -- A received message dies with its turn (docs/2026-10-24-REGIONS-STAGE1.md):
      -- the runtime releases every root an actor took when the turn that
      -- took it ends, so the compiler inserts no `drop` any more (the
      -- autoDrop pass of docs/2026-08-25-MEMORY.md is retired).
      let (tops0, asNotes) = (\(ts, ns) -> (etaPrimitiveValues ts, ns)) (aritySpill tops0R)
      mapM_ putStrLn asNotes
      (sigs, structs, expandU, preludeE, root0E, units0E, tops0E) <-
        expandStructsAndRefined report anchored preludeTops root0 units0 tops0
      let foreignNames = S.fromList [n | TSig n _ _ <- foreignTops]
      (preludeEC, root', units, tops) <-
        checkAndLowerEffects report anchoredDiagnostics opts inp foreignNames unitAnchors solUnitHashes preludeE root0E units0E tops0E
      (preTab, preludeE', root'', units', tops', rootBinds) <-
        checkAndApplyPreconds report anchored codegen diagnostic profile checkOnly preludeEC root' units tops
      -- typecheck the merged expanded program; rewritten tops carry
      -- operator sites resolved to prims / Str.+ / s.(+)
      (inferred, terrs, notes, holes, linsigs, interfaces) <- timed "typecheck" $ do
        rootFile <- canonicalizePath inp
        stdActor <- underHome ("std" </> "actor.fpr") >>= maybe (pure "") canonicalizePath
        let typedPart = concat [bindersOf ts | (f, (_, ts)) <- preludeParsed, takeFileName f == typedPreludePart]
            -- a listed module checked as the program itself has plain names
            rootKeeps n = takeDirectory rootFile == takeDirectory stdActor && intHandleModule rootFile && '@' `notElem` n && n `notElem` typedPart
            intHandles n = rootKeeps n || listed n
            listed = keepsIntHandles
              (bindersOf (mergePreludeParts [ts | (f, (_, ts)) <- preludeParsed, takeFileName f /= typedPreludePart]) List.\\ typedPart)
              [(gnPath n, gnHash n) | n <- snd importGraph]
            prof = if Options.cgTypedActors codegen
              then aotProf {ipScoped = Just (not . intHandles, typedHandles)} else aotProf
            bindersOf ts = [n | TBind n _ _ _ <- ts]
            inf = inferTopsChecked (Namespace rootHash) prof sigs structs tops'
            ts = inferenceDiagnostics inf
            ns = inferenceNotes inf
            hs = inferenceHoles inf
            ls = inferenceLinearity inf
            ifs = inferenceInterfaces inf
        _ <- evaluate (length ts + length hs)
        pure (inf, ts, ns, hs, ls, ifs)
      Editor.inferredTypes report terrs notes
      unless (null terrs) $ do
        putStrLn "=== TYPE ERRORS ==="
        mapM_ (putStrLn . ("  * " ++)) (anchoredDiagnostics terrs)
        mapM_ putStrLn (oldHandleNote (anchoredDiagnostics terrs))
        Editor.diagnostics report "type-error" terrs
        exitFailure
      -- non-fatal inference findings (refutable block lets in 0.18)
      mapM_ (hPutStrLn stderr . ("warning: " ++)) (anchoredDiagnostics (inferenceWarnings inferred))
      validateHolesAndEvidence report holes inferred
      checkedLowering <- timed "typed-core" (either (\reason -> hPutStrLn stderr ("compiler typed Core: " ++ reason) >> exitFailure) evaluate (prepareChecked inferred))
      noteRuntimeHoles holes
      measures <- checkSafetyPhase report anchoredDiagnostics diagnostic opts showTimings unitAnchors expandU preludeE units0L tops notes
      unless (oBuiltin opts) (checkViewPurity report anchored unitAnchors foreignNames tops)
      -- One owned source product supplies the compatibility analyses and
      -- typed structure transformation. Units keep their checked projections;
      -- root clones preserve types/identities before layout and closure lifting.
      specialized <- timed "specialize" $ case specializeCheckedSource checkedLowering of
        Left specErrs -> do
          putStrLn "=== SIG/STRUCT: ERRORS ==="
          mapM_ (putStrLn . ("  * " ++)) (anchored specErrs)
          Editor.legacy report "sig-struct" specErrs
          exitFailure
        Right source -> evaluate source
      let finalTops = specializedTops specialized
      -- ---- whole-program ANALYSES (cheap; codegen below is per-unit) ----
      let preludeHash = hashAST preludeTops
          -- content-addressed cons: every unit's types under ITS hash;
          -- both sides of a `use` compute the same ids from the same AST.
          -- ... and per OWNER, for the stubs: the unit that declares a type
          -- emits its constructors' stubs, the others reference them
          -- (docs/2026-10-19-SHARED-PRELUDE-UNIT.md).  builtinCons rides in
          -- every collectCons; the prelude's map is the one that owns it.
          consPrelude = collectCons preludeHash preludeE
          consRoot = collectCons rootHash root'
          consUnits = [(h, collectCons h uts) | (h, uts) <- units]
          consAll = M.unions (consPrelude : consRoot : map snd consUnits)
          -- C6 stage 3a: which constructor fields hold raw words (fpr_layout_raw)
          -- C6 stage 3c: I64 constructor fields hold raw bits in the images
          -- that publish the masks (fpr_layout_raw) and whose runtime reads
          -- them: hosted Base, 64-bit, not a plugin (registered without masks),
          -- a library, a QOS app (plane memory answers no mask), Sol or the raw ABI
          rawI64 = oBase opts && not (oBuiltin opts || oLib opts || oPlugin opts || oQosApp opts || oSol opts || oArc opts)
                   && Backend.tgtW (oTarget opts) == 8
          rawAll = M.unions (collectRawFields rawI64 preludeHash preludeE : collectRawFields rawI64 rootHash root' : [collectRawFields rawI64 h uts | (h, uts) <- units])
          i64All = if rawI64 then M.unions (collectI64Fields preludeE : collectI64Fields root' : [collectI64Fields uts | (_, uts) <- units]) else M.empty
          -- constructor stub ownership.  Each unit's Core now carries ONLY
          -- the constructor stubs it owns and emits; the others reference the
          -- owner's symbol through schemas/arities like any cross-unit call.
          -- The prelude unit owns the builtin and prelude constructors when
          -- it is emitted, else the root does; a unit owns its own types; the
          -- root its own.  Under the raw ABI the root is the whole program and owns
          -- everything (docs/2026-10-19-SHARED-PRELUDE-UNIT.md).
          preludeEmitted = not (oArc opts) && not (null preludeTops)
          unitsEmitted = not (oArc opts)
          allCons = M.keysSet consAll
          preludeCons = M.keysSet consPrelude
          unitConsOf h = maybe S.empty M.keysSet (lookup h consUnits) `S.difference` M.keysSet builtinCons
          rootElided = (if preludeEmitted then preludeCons else S.empty)
                       `S.union` (if unitsEmitted then S.unions [unitConsOf h | (h, _) <- units'] else S.empty)
          rootCons = allCons `S.difference` rootElided
          preludeElided = allCons `S.difference` preludeCons
          unitElided h = allCons `S.difference` unitConsOf h
          shapes = collectShapes finalTops -- structural fnv ids: globally consistent
          nativeLayouts=Layouts consAll shapes i64All
          exportEntries=map fst (oExports opts)
            ++ [q | TSig q _ _<-finalTops,takeWhile (/='@') q `elem` map fst (oExports opts)]
          -- C adapters enter through the precondition checker when one
          -- exists. It needs the same tagged boundary as the source entry;
          -- otherwise the adapter would pass boxes to a raw checked worker.
          pinnedTypeSpec=S.fromList ("main" : "machineInterrupt" : exportEntries
            ++ [checkedName q 0 | q<-exportEntries,M.member q preTab])
          compileSelected home=compileWithCatalog (fmap ((,) home) carrierCatalog)
          compileWithCatalog catalog mode selected=either (throw . NativeSelectionError) id (selected >>= specializeSelection catalog mode nativeLayouts)
          carrierCatalog
            | not (oPlugin opts || oLib opts || oQosApp opts) && Options.cgPairReturns codegen
              && Backend.tgtW (oTarget opts)==8=Just (checkedTransportCatalog specialized)
            | otherwise=Nothing
          specializeSelection catalog
            | oArc opts = NativeCore.compileSelectionArc (not (oRaw opts)) (if Options.cgTypeSpec codegen then Just pinnedTypeSpec else Nothing)
            | not (Options.cgTypeSpec codegen) = NativeCore.compileSelection
            | oBase opts && not (oSol opts) = NativeCore.compileSelectionBase catalog (remarkMode/=Remark.Off) pinnedTypeSpec
            | otherwise = NativeCore.compileSelection
          prepareRegions result=either error id (Regions.prepare result)
          definitionArities=specializedArities specialized
          selectRoot=selectSpecialized rootCons specialized
          -- The whole-program raw view (cost bounds, region context) still
          -- carries every constructor stub: the analyzer costs constructor
          -- calls from their bodies.
          -- Merging units makes private helpers visible that separate emission
          -- may have to decline. Public cost contracts must cover that tagged
          -- execution as well, including its original constructor allocation.
          costInput=prepareRegions (compileWithCatalog Nothing PreserveCallbacks (selectSpecialized allCons specialized (M.keysSet definitionArities)))
          callbackMode=if Options.cgSpecialize codegen && not (oArc opts) then SpecializeCallbacks else PreserveCallbacks
          nativeUnit home cons unit=compileSelected home PreserveCallbacks (selectUnit cons unit)
          regionContext=Regions.context measures costInput
          -- Receive loops take the loop form on every target. QOS app images
          -- (qa64/qx64/qrv64, --system=qos-portable) are hosted by qosp and own
          -- their heap, so the region hooks work there; they kept the per-turn
          -- trampoline until 2026-11-09, at about 120 ns per round trip
          -- (QOS docs/2026-11-09-ACTOR-ROUND-TRIP.md).
          costTurns = if oBuiltin opts || oArc opts || not (Options.cgReceiveTurns codegen)
            then Regions.bypass costInput
            else either error id (Regions.place
              (Regions.Options False False True (if oQosApp opts then Nothing else Options.cgPersistentLoop codegen) (Backend.tgtW (oTarget opts)==8)) regionContext costInput)
          costProg
            | Options.cgAssumeCheck codegen = Regions.resultProgram costTurns
            | otherwise = M.map (fmap withoutAssumptions) (Regions.resultProgram costTurns)
      checkTidCollisions preludeHash preludeE rootHash root' units
      checkLinearityPhase report anchoredDiagnostics (Options.cgTypedActors codegen) linsigs (inferenceUses inferred) finalTops
      -- ---- resource equations (docs/2026-10-02-RESOURCE-BOUNDS.md) ----
      -- The pass runs when a signature declares a bound (`| work f <= ...`),
      -- or on --cost for the report.  A declared bound is checked against
      -- the derived equation: OVER and UNPROVED are compile errors.
      let declaredAny = or [True | TSig _ _ pres <- finalTops, Just (k, _) <- pres, k `elem` ["$work", "$alloc", "$live"]]
      manifest <- loadManifestOpt report (oManifest opts)
      let (analysis, extraResources) = Resource.analyze
            (if oCost opts then M.keysSet costProg else S.empty)
            measures (maybe M.empty mCoefs manifest) finalTops (Regions.programNative costInput) costProg
      when (oCost opts || declaredAny) $
        runCostAnalysis opts manifest preTab rootBinds anchored costProg analysis
      interfaceName <- emitAcceptedInterfaces opts rootHash root' rootAliases exports interfaces rootBinds accepted
      -- Optional editor inference cannot bypass or time-limit the required
      -- contract checks above. No native emission is needed for this report.
      when (oEditorJSON opts && not (oSol opts) && not (oBuiltin opts)) $
        Editor.resources report costProg preTab (extraResources rootBinds)
      Editor.types report notes
      unless checkOnly $ emitNative EmitInputs
        { eiOpts = opts,
          eiCodegen = codegen,
          eiNative = native,
          eiDiagnostic = diagnostic,
          eiEspHost = espHost,
          eiRemarkMode = remarkMode,
          eiStackBudget = stackBudget,
          eiHeapBudget = heapBudget,
          eiOut = out,
          eiSources = sources,
          eiAnchors = anchors,
          eiExports = exports,
          eiPreTab = preTab,
          eiInterfaces = interfaces,
          eiInterfaceName = interfaceName,
          eiMeasures = measures,
          eiTops = tops,
          eiTops0RL = tops0RL,
          eiDefinitionArities = definitionArities,
          eiPreludeTops = preludeTops,
          eiForeignTops = foreignTops,
          eiPreludeE' = preludeE',
          eiPreludeHash = preludeHash,
          eiRoot' = root',
          eiRoot'' = root'',
          eiRootHash = rootHash,
          eiUnits' = units',
          eiCheckedLowering = checkedLowering,
          eiConsAll = consAll,
          eiShapes = shapes,
          eiRawAll = rawAll,
          eiI64All = i64All,
          eiPreludeEmitted = preludeEmitted,
          eiUnitsEmitted = unitsEmitted,
          eiAllCons = allCons,
          eiRootCons = rootCons,
          eiRootElided = rootElided,
          eiPreludeCons = preludeCons,
          eiPreludeElided = preludeElided,
          eiUnitConsOf = unitConsOf,
          eiUnitElided = unitElided,
          eiPinnedTypeSpec = pinnedTypeSpec,
          eiCallbackMode = callbackMode,
          eiCompileSelected = compileSelected,
          eiSelectRoot = selectRoot,
          eiNativeUnit = nativeUnit,
          eiPrepareRegions = prepareRegions
        }

-- --stdcheck: parse the single file and run the std proof pass
-- (StdBridge lowers the checkable fragment into StdCheck's interval /
-- measure / WCET engine); no code is generated.
runStdCheckMode :: CompileArguments -> IO ()
runStdCheckMode opts0 = do
  inp <- case oFiles opts0 of
    [i] -> pure i
    _ -> putStrLn "usage: fprc --stdcheck <in.fpr>" >> exitFailure >> pure ""
  tops <- parseFile inp
  ok <- runStdCheck tops
  if ok then exitSuccess else exitFailure

parseCliTargets :: CompileArguments -> IO (FilePath, FilePath, Remark.Mode)
parseCliTargets opts0 = do
  (inp, out) <- case oFiles opts0 of
    [i, o] -> pure (i, o)
    _ -> putStrLn "usage: fprc [--system=posix|bare-metal|qos-native|qos-portable] [--host=unix|esp-idf] [--profile=builtin|base|extbase|sol[,effects]] [--raw] [--lib] [--target=rv32|riscv32imc|rv64|a64|a64mac|x64|x64mac|qx64|qrv64|qa64|qa64single|qa64mac] [--plugin] [--rvv] [--stdcheck] [--prelude=FILE] <in.fpr> <out.s>" >> exitFailure >> pure ("", "")
  remarkMode <- either (\why -> hPutStrLn stderr ("error: " ++ why) >> exitFailure) pure (Remark.parseMode (oRemarks opts0))
  when (oCheckOnly opts0 && remarkMode /= Remark.Off) $
    hPutStrLn stderr "error: optimization remarks require native compilation; omit --check-only" >> exitFailure
  when (maybe False (`notElem` ["summary", "json"]) (oCallables opts0)) $
    hPutStrLn stderr "error: --callables expects summary or json" >> exitFailure
  when (isJust (oCallables opts0) && (oCheckOnly opts0 || oEditorJSON opts0)) $
    hPutStrLn stderr "error: --callables requires native compilation; omit --check-only/--editor-json" >> exitFailure
  pure (inp, out, remarkMode)

-- the PROFILE is the file's: `profile base.` (or `unsafe base.`), a
-- .sol file is sol; the flag serves a file that says nothing, and
-- may not contradict one that does.  Base is the default.
resolveProfile :: Editor.Report -> CompileArguments -> FilePath -> [STop] -> IO (Maybe String, String, String -> IO ())
resolveProfile report opts0 inp rootTopsParsed = do
  let declared = case declaredProfile rootTopsParsed of
        Just d -> Just d
        Nothing | takeExtension inp == ".sol" -> Just "sol"
                | otherwise -> Nothing
      refuse m = Editor.problem report "profile" m Nothing >> hPutStrLn stderr ("error: " ++ m) >> exitFailure
  profile <- case (declared, oProfileFlag opts0) of
    (Just d, Just _) | f : _ <- filter (`notElem` fileFeatures inp rootTopsParsed) (oFeaturesFlag opts0), isJust (declaredProfile rootTopsParsed) ->
      refuse ("the file's profile line does not list `" ++ f ++ "` but the command line asks for it (the file decides: write `profile " ++ d ++ ", " ++ f ++ ".`)") >> pure d
    (Just d, Just f) | d /= f -> refuse ("the file declares `profile " ++ d ++ ".` but the command line asks for " ++ f) >> pure d
    (Just d, _) -> pure d
    (Nothing, Just f) -> pure f
    (Nothing, Nothing) -> pure "base"
  pure (declared, profile, refuse)

-- --prelude=FILE as given; no flag = the prelude beside the binary
-- (under Home.fprHome: core/builtin.fpr for the builtin profile,
-- core/prelude.fpr for the others), so `fpr compile x.fpr x.s` means the
-- same thing from any directory; --prelude= (empty) = none. A file named
-- prelude.fpr is the Base prelude and brings the builtin.fpr beside it
-- first (Home.preludeParts, docs/2026-12-09-BUILTIN-PRELUDE.md).
-- --foreign=FILE: the primitives the SYSTEM supplies, declared by whoever
-- implements them (docs/2026-09-19-HAL.md).
loadPreludeAndForeign ::
  Editor.Report ->
  Bool ->
  Options.CompilerOptions ->
  CompileArguments ->
  IO ([(FilePath, (String, [STop]))], [STop], M.Map FilePath String, [STop])
loadPreludeAndForeign report showTimings configuration opts = do
  prelude <- case oPrelude opts of
    Just "" -> pure Nothing
    Just f -> pure (Just f)
    Nothing | oBuiltin opts -> underHome ("core" </> "builtin.fpr")
            | otherwise -> underHome ("core" </> "prelude.fpr")
  let typedPart f = [takeDirectory f </> typedPreludePart | takeFileName f == "prelude.fpr", Options.cgTypedActors (Options.codegenOptions configuration)]
  preludeFiles <- maybe (pure []) (\f -> (++ typedPart f) <$> preludeParts f) prelude
  preludeParsed <- phaseTime showTimings "parse-prelude" (mapM (\f -> (,) f <$> parseFileSrcEditor report f) preludeFiles)
  let preludeTops0 = mergePreludeParts [tops | (_, (_, tops)) <- preludeParsed]
      envForeign = Options.driverForeign (Options.driverOptions configuration)
  -- --foreign=FILE: the primitives the SYSTEM supplies, declared by whoever
  -- implements them.  The compiler used to type every QOS device and system
  -- primitive itself (glRender, blkRead, Pin.*, Sys.caps, Apps.*): a language
  -- that named one operating system's HAL.  Such a file holds signatures and
  -- nothing else -- a signature with no definition is a foreign declaration,
  -- resolved at link time to an fpr_g_ symbol -- and joins the prelude, so
  -- every unit sees the names exactly as it saw the builtins.  docs/2026-09-19-HAL.md.
  -- FPR_FOREIGN (a path list, like FPR_PATH) names such files for every
  -- invocation in a tree that exports it; the flag adds to it
  foreignInputs <- forM (envForeign ++ oForeign opts) $ \f -> do
    (source, ts) <- parseFileSrcEditor report f
    let strays = [n | TBind n _ _ _ <- ts]
    unless (null strays) $ do
      hPutStrLn stderr ("--foreign=" ++ f ++ ": declarations only; it defines " ++ unwords (take 5 strays))
      exitFailure
    pure (f, source, [t | t@(TSig {}) <- ts])
  let foreignTops = concat [ts | (_, _, ts) <- foreignInputs]
      foreignSources = M.fromList [(file, source) | (file, source, _) <- foreignInputs]
      preludeTops = preludeTops0 ++ foreignTops
  pure (preludeParsed, foreignTops, foreignSources, preludeTops)

-- ONE grammar, profile-gated views: `>` top-level statements are the
-- sol/HostedBytecode surface.  Outside that view they are a profile
-- error, not a parse error -- the sentence is grammatical everywhere,
-- it just isn't part of this profile's contract.
validateRootSurface :: Bool -> CompileArguments -> FilePath -> Bool -> [STop] -> IO [STop]
validateRootSurface checkOnly opts inp solView rootTops0 = do
  let (rootTops, nEvals) = desugarEvals rootTops0
  when (nEvals > 0 && not solView) $ do
    hPutStrLn stderr ("error: " ++ show nEvals ++ " top-level `>` statement(s): the sol profile's surface (declare `profile sol.`, or name the file .sol)")
    exitFailure
  when (nEvals > 0 && any isMain rootTops0) $ do
    hPutStrLn stderr "error: both `main` and top-level `>` statements -- the `>` list IS main in the sol view"
    exitFailure
  -- An executable starts at `main`. Check-only also serves editors opening
  -- library/source modules: check their definitions normally, without an
  -- executable entry point or the qualification introduced by --lib.
  when (not checkOnly && nEvals == 0 && not (oPlugin opts) && not (oLib opts) && not (any isMain rootTops0)) $ do
    hPutStrLn stderr ("error: " ++ inp ++ " has no `main` (a program starts at main; a library unit is built with --module)")
    exitFailure
  pure rootTops

-- an ordered Map built by a fold is built in a MapLin and frozen once
-- (Frontend/OwnedMapFold.hs; FPR_NO_OWNED_MAP_FOLD=1 turns it off), a list
-- kept by key in a fold is kept in a table and listed once
-- (Frontend/KeyedListFold.hs; FPR_NO_KEYED_LIST_FOLD=1), a map that changes
-- few elements shares the rest, and a fold that appends to its list builds it
-- reversed (Frontend/ListRewrites.hs; FPR_SHARED_MAP=1 turns the first on,
-- FPR_NO_SNOC_FOLD=1 the second off).  Same profiles as the owned map folds.
applyRootListRewrites :: Options.CodegenOptions -> Bool -> [STop] -> IO [STop]
applyRootListRewrites codegen rootRewrites rootTops = do
  let ownedFolds = Options.cgOwnedMapFold codegen && rootRewrites
      rootTopsOwned = if ownedFolds then fst (ownedMapFolds rootTops) else rootTops
      (rootTopsKeyed, nKeyed) = if rootRewrites && Options.cgKeyedListFold codegen then keyedListFolds rootTopsOwned else (rootTopsOwned, [])
      (rootTopsShared, nShared) = if rootRewrites && Options.cgSharedMap codegen then sharedMaps rootTopsKeyed else (rootTopsKeyed, [])
      (rootTopsLoaded, nSnoc) = if rootRewrites && Options.cgSnocFold codegen then snocFolds rootTopsShared else (rootTopsShared, [])
  listNotes <- lookupEnv "FPR_LIST_REWRITE_NOTES"
  when (listNotes == Just "1") $
    hPutStrLn stderr ("list rewrites: " ++ show (length nKeyed) ++ " keyed-list folds, " ++ show (length nShared) ++ " shared maps, " ++ show (length nSnoc) ++ " snoc folds"
                      ++ concat ["\n  " ++ kind ++ " in " ++ f | (kind, fs) <- [("keyed-list fold", nKeyed), ("shared map", nShared), ("snoc fold", nSnoc)], f <- fs])
  pure rootTopsLoaded

-- the std layer gate (Layers.hs): on the resolved graph, before any
-- pruning, so an unused import is judged like a used one.
-- The ceiling is the profile's; a program that names none compiles
-- as base and has base's ceiling (the message says which it was).
-- FPR_LAYER_GATE=report prints every finding and goes on; =off skips
-- the gate.
enforceLayerGate :: Editor.Report -> CompileArguments -> String -> Maybe String -> [STop] -> (GraphNode, [GraphNode]) -> IO ()
enforceLayerGate report opts0 profile declared rootTopsParsed importGraph = do
  gateMode <- fromMaybe "enforce" <$> lookupEnv "FPR_LAYER_GATE"
  unless (gateMode == "off") $ do
    let declaredCeiling = if isJust declared || isJust (oProfileFlag opts0) then Just profile else Nothing
    layered <- Layers.layerReport declaredCeiling importGraph
    -- an unsafe root (`unsafe program.`, `unsafe base.`) is told to
    -- write `unsafe extbase.`, which keeps its blanket marker
    let rootUnsafe = or [True | TSig "$module" _ pres <- rootTopsParsed, Just ("$unsafe", _) <- pres]
        findings = map (Layers.renderFindingAs (if rootUnsafe then "unsafe" else "profile")) (Layers.lrFindings layered)
    if gateMode == "report"
      then do
        mapM_ (\m -> hPutStrLn stderr ("layer: " ++ m)) findings
        mapM_ (\p -> hPutStrLn stderr ("layer: " ++ p ++ " is a committed version from the store, and std/layer-identities.tsv has no row for its hash: its layer is not known")) (Layers.lrPinned layered)
      else unless (null findings) $ do
        mapM_ (\m -> Editor.problem report "layer" m Nothing) findings
        hPutStrLn stderr (List.intercalate "\n" (map ("error: " ++) findings))
        exitFailure

-- a root definition named like a prelude function (a builtin primitive and a
-- prelude structure are refused too, below): the root's names stay unqualified
-- and the prelude is spliced in front of them, so the two definitions would be
-- typed as ONE function (unification errors naming neither). Refuse it here
-- with the prelude's line, as the Sol VM's pipeline does (sol-vm/Sol/Main.hs,
-- "prelude-name"). Imported modules are qualified by their hash and never
-- clash; a name the prelude (or --foreign) only declares with a bare signature
-- defines nothing and is not refused. docs/2026-12-10-PRELUDE-NAME-CLASH.md.
checkPreludeNameClashes ::
  Editor.Report ->
  FilePath ->
  String ->
  [STop] ->
  [(FilePath, (String, [STop]))] ->
  [STop] ->
  [(String, [STop])] ->
  IO ()
checkPreludeNameClashes report inp rootSrc rootTops0 preludeParsed preludeTops units0L = do
  home <- fprHome
  let preludeAnchors = M.unions (reverse [bindAnchors pp src tops | (pp, (src, tops)) <- preludeParsed])
      preludeNames = S.fromList [n | TBind n _ _ _ <- preludeTops]
      rootDefined = List.nub [n | TBind n _ _ _ <- rootTops0, S.member n preludeNames]
      -- a bare builtin primitive (send, keep, read, ...) is in every
      -- program's environment too: a root definition would replace it
      -- for the prelude and std as well, and the errors land there
      builtinNames = S.fromList [n | n <- M.keys builtinEnv, '.' `notElem` n]
      -- only a builtin something else calls: the prelude or an imported
      -- module (a module's own `read` is qualified and clashes with nothing)
      calledElsewhere = S.fromList
        [ v
        | TBind _ ps _ body <- preludeTops ++ concatMap snd units0L,
          v <- sFree body,
          v `notElem` concatMap patVars ps
        ]
      rootBuiltins = List.nub [n | TBind n _ _ _ <- rootTops0, S.member n builtinNames, S.member n calledElsewhere, not (S.member n preludeNames)]
      rootAnchors = bindAnchors inp rootSrc rootTops0
      clash n =
        let here = maybe "" (\(f, l) -> f ++ ":" ++ show l ++ ": ") (M.lookup n rootAnchors)
            there = maybe "" (\(f, l) -> " (" ++ makeRelative home f ++ ":" ++ show l ++ ")") (M.lookup n preludeAnchors)
         in here ++ n ++ " is defined in the prelude" ++ there ++ "; a program cannot define it again: choose another name"
      -- a root constructor named like a prelude structure (Bytes, Str,
      -- List, ...): the structure is a value of that name, and the
      -- constructor's uses were typed against its fields
      preludeStructs = S.fromList [n | TStruct n _ _ <- preludeTops]
      rootCtorClash = List.nub [c | TType _ _ _ cs <- rootTops0, (c, _) <- cs, S.member c preludeStructs]
      structAnchors = M.fromList
        [ (n, (pp, i))
        | (pp, (src, tops)) <- preludeParsed,
          TStruct n _ _ <- tops,
          (i, l) <- take 1 [(i, l) | (i, l) <- zip [1 :: Int ..] (lines src), (n ++ " = Struct") `List.isPrefixOf` l]
        ]
      ctorClash c =
        let there = maybe "" (\(f, l) -> " (" ++ makeRelative home f ++ ":" ++ show l ++ ")") (M.lookup c structAnchors)
         in inp ++ ": constructor " ++ c ++ " has the name of the prelude's " ++ c ++ " structure" ++ there ++ ", in every program: choose another name"
      builtinClash n =
        let here = maybe "" (\(f, l) -> f ++ ":" ++ show l ++ ": ") (M.lookup n rootAnchors)
         in here ++ n ++ " is a builtin primitive, in every program; a program cannot define it again: choose another name"
  unless (null rootDefined && null rootBuiltins && null rootCtorClash) $ do
    let ms = map clash rootDefined ++ map builtinClash rootBuiltins ++ map ctorClash rootCtorClash
    mapM_ (\m -> Editor.problem report "prelude-name" m Nothing) ms
    hPutStrLn stderr (List.intercalate "\n" (map ("error: " ++) ms))
    exitFailure

-- a type name in a root signature or constructor that nothing
-- declares (`f : Strng -> Int`): the checker would treat it as an
-- opaque type and report the first mismatch against it instead.
-- Qualified names (M.T) are the loader's to resolve.
checkUnknownTypes :: Editor.Report -> FilePath -> String -> [STop] -> [STop] -> [STop] -> [STop] -> IO ()
checkUnknownTypes report inp rootSrc rootTopsParsed tops0RL root0L preludeTops = do
  let declaredTypes = S.fromList (concat [declName t | t <- tops0RL ++ root0L ++ rootTopsParsed ++ preludeTops])
      declName = \case
        TType n _ _ _ -> [n]
        TShape n _ -> [n]
        TAlias n _ -> [n]
        TRefine n _ _ _ -> [n]
        TStruct n _ _ -> [n]
        TSigDef n _ -> [n]
        TEffect n _ -> [n]
        _ -> []
      tyNames = \case
        TCon n as -> n : concatMap tyNames as
        TTup ts -> concatMap tyNames ts
        TArrT x y -> tyNames x ++ tyNames y
        TVApp _ as -> concatMap tyNames as
        TRecT fs _ -> concatMap (tyNames . snd) fs
        _ -> []
      primitiveTypes = S.fromList ["Int", "String", "Str", "Bool", "Unit", "F64", "F32", "I64", "I32", "Addr", "List", "Option", "Result", "Vector", "VectorLin", "MapLin", "FixedMap", "Q", "Actor", "Self", "Me", "Reply", "AnyActor", "Bytes", "Word"]
      -- `Map 1` and other linear forms are resolved by Frontend.LinearForms
      known n = S.member n declaredTypes || S.member n primitiveTypes || any (`elem` (".#? @" :: String)) n || n == "??"
      sigTypes = [(f, n) | TSig f (as, r) _ <- rootTopsParsed, take 1 f /= "$", t <- r : as, n <- tyNames t, take 1 n /= "$"]
        ++ [(c, n) | TType _ _ _ cs <- rootTopsParsed, (c, ts) <- cs, t <- ts, n <- tyNames t]
      unknownTypes = List.nubBy (\(_, a') (_, b') -> a' == b') [(f, n) | (f, n) <- sigTypes, not (known n)]
      rootSigAnchors = bindAnchors inp rootSrc rootTopsParsed
      unknownMsg (f, n) =
        let here = maybe (inp ++ ": ") (\(fl, l) -> fl ++ ":" ++ show l ++ ": ") (M.lookup f rootSigAnchors)
         in here ++ "in " ++ f ++ ": unknown type " ++ n ++ ": no declaration, import or alias names it"
  unless (null unknownTypes) $ do
    let ms = map unknownMsg unknownTypes
    mapM_ (\m -> Editor.problem report "unknown-type" m Nothing) ms
    hPutStrLn stderr (List.intercalate "\n" (map ("error: " ++) ms))
    exitFailure

-- first-class paths: validate + desugar @Shape.path literals on the
-- surface tree, first transform after load (ONE table from the
-- merged program, so root and unit rewrites agree; the generated
-- records then flow through every later pass like user code).
expandProgramPaths ::
  Editor.Report ->
  ([String] -> [String]) ->
  [STop] ->
  [STop] ->
  [(String, [STop])] ->
  IO ([STop], [STop], [(String, [STop])])
expandProgramPaths report anchored tops0RL root0L units0L = do
  let ptbl = shapeTyTable tops0RL
      ttbl = typeTyTable tops0RL
      (pathErrsM, tops0R) = expandPathLits ptbl ttbl tops0RL
      (pathErrsR, root0) = expandPathLits ptbl ttbl root0L
      unitsPR = [(h, expandPathLits ptbl ttbl uts) | (h, uts) <- units0L]
      -- a module reached by two spellings (`ep` and `../programs/mods/ep`,
      -- a pin and a path) is ONE unit: its hash is its identity.  Listed
      -- twice it was compiled once (the cache) and linked twice (duplicate
      -- symbols, 2026-10-02).
      units0 = dedupeUnits [(h, ts) | (h, (_, ts)) <- unitsPR]
      pathErrs = List.nub (pathErrsM ++ pathErrsR ++ concat [es | (_, (es, _)) <- unitsPR])
  unless (null pathErrs) $ do
    putStrLn "=== PATH LITERALS: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) (anchored pathErrs)
    Editor.legacy report "path-literal" pathErrs
    exitFailure
  pure (tops0R, root0, units0)

-- Privileged builtins (std/map's trie node access: nodeGet,
-- nodeWith, nodeSet).  Their schemes are deliberately loose
-- (`Int -> a -> a`) and they read and store a cell by field number
-- with no layout check, so a program that names them can mutate an
-- immutable value or read past a cell.  Only the modules listed in
-- privilegedBuiltinModules, resolved under FPR_HOME, may mention them.
checkPrivilegedBuiltins ::
  Editor.Report ->
  ([String] -> [String]) ->
  FilePath ->
  M.Map Name (FilePath, Int) ->
  [STop] ->
  [(String, [STop])] ->
  IO ()
checkPrivilegedBuiltins report anchored inp unitAnchors root0 units0 = do
  privileged <- privilegedModulePaths
  let privHashes = S.fromList [drop 1 h | (n, (p, _)) <- M.toList unitAnchors, S.member p privileged,
                                          let h = dropWhile (/= '@') n, not (null h)]
  rootPrivileged <- (`S.member` privileged) <$> canonicalPathOr inp
  let privErrs =
        [ "in " ++ n ++ ": " ++ b ++ " is a privileged builtin (std/map only): user code cannot call it"
          | (h, uts) <- ("", root0) : units0, if null h then not rootPrivileged else S.notMember h privHashes,
            (n, b) <- privilegedMentions uts ]
  unless (null privErrs) $ do
    putStrLn "=== PRIVILEGED BUILTINS: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) (anchored privErrs)
    Editor.legacy report "privileged-builtin" privErrs
    exitFailure

-- ---- ML-style modules: expand sigs/structures and refined aliases ----
-- The global sig table spans units (prelude sigs are visible
-- everywhere). Structs expand per-unit to flat `Numeric.+` globals
-- plus a first-class record; codegen stays per-unit, cached.
expandStructsAndRefined ::
  Editor.Report ->
  ([String] -> [String]) ->
  [STop] ->
  [STop] ->
  [(String, [STop])] ->
  [STop] ->
  IO (Sigs, Structs, [STop] -> [STop], [STop], [STop], [(String, [STop])], [STop])
expandStructsAndRefined report anchored preludeTops root0 units0 tops0 = do
  let sigs = sigTable tops0
      structs = structTable tops0
      -- refined aliases expand into parameter contracts in every list
      -- downstream reads (Precond.expandRefined)
      refined = refinedTable tops0
      ctorRefs = refinedCtors refined tops0
      refinedErrs = refinedErrors refined tops0
      expandU uts = expandRefined refined ctorRefs (snd (expandStructs sigs uts))
      preludeExpErrs = fst (expandStructs sigs preludeTops)
      preludeE = expandU preludeTops
      -- the arity spilling done to tops0 (compileWithReport) reaches the ASTs
      -- codegen actually consumes: root codegen reads finalTops (derived from
      -- tops0), but UNIT codegen reads units0; root0 is transformed too so root'
      -- (used for cons/tid tables) matches what the root emits.  Notes are
      -- dropped here: the pass over tops0 already printed the same lines.
      root0E = expandU (etaPrimitiveValues (fst (aritySpill root0)))
      units0E = [(h, expandU (etaPrimitiveValues (fst (aritySpill uts)))) | (h, uts) <- units0]
      tops0E = expandU tops0
  unless (null refinedErrs) $ do
    putStrLn "=== PRECONDITION: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) (anchored refinedErrs)
    Editor.legacy report "precondition" refinedErrs
    exitFailure
  unless (null preludeExpErrs) $ do
    putStrLn "=== SIG/STRUCT: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) (anchored preludeExpErrs)
    Editor.legacy report "sig-struct" preludeExpErrs
    exitFailure
  pure (sigs, structs, expandU, preludeE, root0E, units0E, tops0E)

-- ---- effects & coeffects (checking + hidden context-arg lowering) ----
-- `| trusted pure` is believed only in the prelude and in units on
-- the trust list (v1.0 Q3, option A1).
checkAndLowerEffects ::
  Editor.Report ->
  ([Diagnostic] -> [String]) ->
  CompileArguments ->
  FilePath ->
  S.Set Name ->
  M.Map Name (FilePath, Int) ->
  S.Set String ->
  [STop] ->
  [STop] ->
  [(String, [STop])] ->
  [STop] ->
  IO ([STop], [STop], [(String, [STop])], [STop])
checkAndLowerEffects report anchoredDiagnostics opts inp foreignNames unitAnchors solUnitHashes preludeE root0E units0E tops0E = do
  trustedPathsE <- trustedLibraryPaths
  rootTrustedE <- (`S.member` trustedPathsE) <$> canonicalizePath inp
  let trustedHashesE = S.fromList [drop 1 h | (n, (p, _)) <- M.toList unitAnchors, S.member p trustedPathsE, let h = dropWhile (/= '@') n, not (null h)]
      preludeNamesE = S.fromList [n | TBind n _ _ _ <- preludeE]
      isTrustedE n = S.member n preludeNamesE || case dropWhile (/= '@') n of
        '@' : h -> S.member h trustedHashesE
        _ -> rootTrustedE
      -- which names are in a file without the `effects` feature: a unit's
      -- names carry its hash, the root's (and the prelude's) none
      plainHashesE = S.fromList [h | (h, uts) <- units0E, not (fileHasEffects (if S.member h solUnitHashes then ".sol" else "") uts)]
      rootEffectsE = fileHasEffects inp root0E
      isPlainE n = case dropWhile (/= '@') n of
        '@' : h -> S.member h plainHashesE
        _ -> not rootEffectsE
      -- a name from a spliced unit carries `@hash`: a library function, whose
      -- requirements must be declared rather than inferred
      -- (EffectEnv's second field)
      effRes = checkEffectsIn (impureViewPrimitives `S.union` foreignNames) (EffectEnv isTrustedE ('@' `elem`) isPlainE (const Nothing)) tops0E
      -- a program that uses none of the surface skips the pass
      effectsUsed = oSol opts || usesEffectSurface tops0E
      effErrs = if effectsUsed then effectDiagnostics effRes else []
  -- every profile, builtin included (review bug 10: a builtin unit used
  -- to fail later with an unbound `$ef_missing` name)
  unless (null effErrs) $ do
    putStrLn "=== EFFECTS: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) (anchoredDiagnostics effErrs)
    Editor.diagnostics report "effects" effErrs
    exitFailure
  let lowerE = if effectsUsed then lowerCoeffects effRes True else id
  pure (lowerE preludeE, lowerE root0E, [(h, lowerE uts) | (h, uts) <- units0E], lowerE tops0E)

-- ---- preconditions (contracts): signatures may constrain params,
-- (n : Int | n > 0).  Discharge obligations statically from local
-- facts (clause guards, case discrimination, own preconditions),
-- insert blame-carrying runtime checks otherwise.  Runs BEFORE
-- inference so inserted checks are typechecked + operator-resolved
-- like any user code; the merged table spans units, and the pass
-- is deterministic per-bind so unit and root rewrites agree.
checkAndApplyPreconds ::
  Editor.Report ->
  ([String] -> [String]) ->
  Options.CodegenOptions ->
  Options.DiagnosticOptions ->
  String ->
  Bool ->
  [STop] ->
  [STop] ->
  [(String, [STop])] ->
  [STop] ->
  IO (PreTable, [STop], [STop], [(String, [STop])], [STop], S.Set Name)
checkAndApplyPreconds report anchored codegen diagnostic profile checkOnly preludeEC root' units tops = do
  let preTab = preTable tops
      -- proved and caller-checked predicates stay in the program as
      -- assumptions for the range pass, on the profiles that run it
      preIntTab = (preInts tops) {piAssume = Options.cgAssume codegen && profile /= "sol"}
      preFragErrs = validatePre preTab ++ validatePreUses preTab tops
  unless (null preFragErrs) $ do
    putStrLn "=== PRECONDITION: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) (anchored preFragErrs)
    Editor.legacy report "precondition" preFragErrs
    exitFailure
  let (pnAll, tops') = applyPreconds preTab preIntTab tops
      -- Bodyless foreign signatures keep a global name across imports.
      -- Their checked entries must have one owner, even when multiple
      -- units declare the same primitive. Keep signatures in each unit
      -- for inference, but emit the shared entry once with the root.
      foreignContracts = M.keysSet preTab `S.difference` bindNames tops
      sharedEntryNames = S.fromList
        [checkedName n k | n <- S.toList foreignContracts,
          Just ps <- [M.lookup n preTab], k <- [0 .. length ps - 1],
          entryNeeded ps k]
      sharedEntryTops = [t | t <- tops', case t of
        TBind n _ _ _ -> n `S.member` sharedEntryNames
        TSig n _ _ -> n `S.member` sharedEntryNames
        _ -> False]
      removeShared = filter (\t -> case t of
        TBind n _ _ _ -> n `S.notMember` sharedEntryNames
        _ -> True)
      preludeE' = removeShared (snd (applyPreconds preTab preIntTab preludeEC))
      root'' = removeShared (snd (applyPreconds preTab preIntTab root')) ++ sharedEntryTops
      units' = [(h, removeShared (snd (applyPreconds preTab preIntTab uts))) | (h, uts) <- units]
      rootBinds = S.fromList [fst3 b | b@TBind {} <- root']
      pnRoot = [n | n <- pnAll, S.member (pnCaller n) rootBinds]
      nDis = length [() | n <- pnAll, pnStatus n == Discharged]
      nRt = length [() | n <- pnAll, pnStatus n == RuntimeCheck]
      nTrap = length [() | n <- pnAll, pnStatus n == BuiltinTrap]
      msgs = refusals pnAll
  unless (null msgs) $ do
    putStrLn "=== PRECONDITION: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) msgs
    Editor.legacy report "precondition" msgs
    exitFailure
  -- per-obligation notes are telemetry, not signal: 100+ lines per
  -- compile buried the errors.  FPR_PRECOND_NOTES=1 restores them;
  -- the one-line summary below always prints.
  when (Options.diagPreconditions diagnostic) $ mapM_ (putStrLn . renderNote) pnRoot
  unless (null pnAll) $
    putStrLn ("precond: " ++ show (length pnAll) ++ " obligations: "
              ++ show nDis ++ " discharged, " ++ show nRt
              ++ " runtime-checked, " ++ show nTrap ++ " builtin traps")
  -- `fpr check` lists the run-time checks this file's own code gets, so
  -- an unproved precondition is as visible as a type error avoided
  when checkOnly $
    forM_ [n | n <- pnRoot, pnStatus n == RuntimeCheck] $ \n ->
      putStrLn ("precond: runtime check: " ++ pnCaller n
                ++ (if pnCallee n == "require" then ": require (" else " -> " ++ pnCallee n ++ " (")
                ++ pnPred n ++ ")")
  pure (preTab, preludeE', root'', units', tops', rootBinds)

-- typed holes: NAMED holes typecheck everything around them and
-- then refuse to compile, with the inferred type -- exactly the
-- "let it typecheck, don't let it ship" contract.  ?? holes were
-- elaborated to runtime traps and pass through.
validateHolesAndEvidence :: Editor.Report -> [(Name, String)] -> InferenceResult -> IO ()
validateHolesAndEvidence report holes inferred = do
  let named = [(n, t) | (n, t) <- holes, not (null n)]
  unless (null named) $ do
    putStrLn "=== TYPED HOLES ==="
    mapM_ (\(n, t) -> putStrLn ("  * got into a typed hole, ?" ++ n ++ " : " ++ t)) named
    Editor.legacy report "typed-hole" ["got into a typed hole, ?" ++ n ++ " : " ++ t | (n, t) <- named]
    unless (null [t | (_, t) <- holes, False]) (pure ())
    exitFailure
  case inferenceEvidence inferred of
    Right (Just _) -> pure ()
    Left reason -> hPutStrLn stderr ("compiler inference evidence: " ++ reason) >> exitFailure
    Right Nothing -> hPutStrLn stderr "compiler inference evidence: capture missing" >> exitFailure

-- the ?? holes (runtime traps), noted once typed Core is prepared, as before
-- the split: a typed Core failure prints only its reason
noteRuntimeHoles :: [(Name, String)] -> IO ()
noteRuntimeHoles holes =
  unless (null [() | (n, _) <- holes, null n]) $
    mapM_ (\(_, t) -> putStrLn ("note: ?? hole (runtime trap) : " ++ t)) [h | h@(n, _) <- holes, null n]

-- the safe/unsafe line (Safety.hs): recursion and unsafe-taint must be
-- DECLARED. --no-safety exists for transition only.
checkSafetyPhase ::
  Editor.Report ->
  ([Diagnostic] -> [String]) ->
  Options.DiagnosticOptions ->
  CompileArguments ->
  Bool ->
  M.Map Name (FilePath, Int) ->
  ([STop] -> [STop]) ->
  [STop] ->
  [(String, [STop])] ->
  [STop] ->
  [(Name, String)] ->
  IO (M.Map Name Measure)
checkSafetyPhase report anchoredDiagnostics diagnostic opts showTimings unitAnchors expandU preludeE units0L tops notes
  | oNoSafety opts || oBuiltin opts = pure (fst (measureCheck tops))
  | otherwise = phaseTime showTimings "safety" $ do
      -- FPR_SAFETY_NO_TRUST=1 audits the trust list itself: no library is
      -- believed, so a trusted module's hidden unsafety is reported like any
      -- other (tests/sol-checks/std-hidden-unsafe.sol; v1.0 goal amendment §1.6)
      noTrust <- (== Just "1") <$> lookupEnv "FPR_SAFETY_NO_TRUST"
      trustedPaths <- if noTrust then pure S.empty else trustedLibraryPaths
      let trustedAnchors = filter (\(_, (p, _)) -> S.member p trustedPaths) (M.toList unitAnchors)
          trustedHashes = S.fromList [drop 1 h | (n, _) <- trustedAnchors, let h = dropWhile (/= '@') n, not (null h)]
          trustedTops = preludeE ++ concat [expandU ts | (h, ts) <- units0L, S.member h trustedHashes]
          preludeNames = S.fromList [n | TBind n _ _ _ <- trustedTops]
          -- on the tops BEFORE precondition insertion (as Sol does): the
          -- inserted guards wrap call arguments, and a measure must read
          -- the user's arguments to verify the descent
          safety = checkSafety preludeNames tops notes
          serrs = safetyDiagnostics safety
          ssug = safetySuggestions safety
      unless (null serrs) $ do
        putStrLn "=== SAFETY: the safe/unsafe line ==="
        mapM_ (putStrLn . ("  * " ++)) (anchoredDiagnostics serrs)
        Editor.diagnostics report "safety" serrs
        when (Options.diagUnsafeSuggest diagnostic && not (null ssug)) $ do
          putStrLn "-- paste-ready signatures (inferred types):"
          mapM_ (putStrLn . ("SUGGEST " ++)) ssug
        exitFailure
      pure (safetyMeasures safety)

checkViewPurity :: Editor.Report -> ([String] -> [String]) -> M.Map Name (FilePath, Int) -> S.Set Name -> [STop] -> IO ()
checkViewPurity report anchored unitAnchors foreignNames tops = do
  let gameApps = S.fromList
        [ n
          | (n, (p, _)) <- M.toList unitAnchors,
            takeWhile (/= '@') n == "app",
            ("std" </> "game.fpr") `List.isSuffixOf` p
        ]
      vpErrs = viewPurityErrors gameApps (impureViewPrimitives `S.union` foreignNames) tops
  unless (null vpErrs) $ do
    putStrLn "=== VIEW PURITY: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) (anchored vpErrs)
    Editor.legacy report "view-purity" vpErrs
    exitFailure

-- tid collision check (fnv32 is probabilistic; fail LOUDLY)
checkTidCollisions :: String -> [STop] -> String -> [STop] -> [(String, [STop])] -> IO ()
checkTidCollisions preludeHash preludeE rootHash root' units = do
  let tidDecls =
        [ (t, ownerT ++ "." ++ n)
          | (ownerT, ownerH, uts) <-
              ("prelude", preludeHash, preludeE)
                : ("root", rootHash, root')
                : [(take 12 h, h, uts) | (h, uts) <- units],
          TType n _ _ _ <- uts,
          let t = tidFor ownerH n
        ]
      -- real tid clash check: same tid, different qualified type name
      byTid = M.fromListWith (++) [(t, [q]) | (t, q) <- tidDecls]
      bad = [(t, qs) | (t, qs) <- M.toList byTid, length (S.toList (S.fromList qs)) > 1]
  unless (null bad) $ do
    putStrLn "=== TYPEID COLLISION (content-addressed tid clash; rename a type) ==="
    forM_ bad $ \(t, qs) -> putStrLn ("  tid " ++ show t ++ ": " ++ unwords qs)
    exitFailure

-- linearity shapes come from THREE sources, most-authored
-- first (M.union is left-biased): explicit TSigs, then the
-- INFERRED types of unannotated binds, then the builtin
-- prims' own types (Vector.push consumes a Vector because its
-- type says so).  Before the latter two, an unannotated
-- function -- main included -- could double-free a Vec and
-- compile "linearity OK": the checker only knew declared
-- sigs, so let-bound results of Vec prims were untracked
-- and sigless params defaulted to unrestricted.
checkLinearityPhase :: Editor.Report -> ([Diagnostic] -> [String]) -> Bool -> [(Name, ([LShape], LShape))] -> Uses -> [STop] -> IO ()
checkLinearityPhase report anchoredDiagnostics typedActors linsigs uses finalTops = do
  let li0 = buildLinInfo finalTops
      li =
        li0
          { liSigs =
              liSigs li0
                `M.union` M.fromList linsigs
                `M.union` (if typedActors then receiveLinShapes (liAnswers li0) (liLinTys li0) else M.empty)
                `M.union` builtinLinShapes (liLinTys li0),
            liUses = uses
          }
      linearity = checkLinearity li finalTops
      lerrs = linearityDiagnostics linearity
  unless (null (liLinTys li)) $
    putStrLn ("linear types: " ++ unwords (liLinTys li))
  unless (null lerrs) $ do
    putStrLn "=== LINEARITY: ERRORS ==="
    mapM_ (putStrLn . ("  * " ++)) (anchoredDiagnostics lerrs)
    Editor.diagnostics report "linearity" lerrs
    exitFailure

loadManifestOpt :: Editor.Report -> Maybe FilePath -> IO (Maybe Manifest)
loadManifestOpt _ Nothing = pure Nothing
loadManifestOpt report (Just path) = do
  r <- readManifest path
  case r of
    Left err -> putStrLn ("=== MANIFEST: ERROR ===\n  * " ++ err) >> exitFailure
    Right m -> do
      body <- readFile path
      Editor.source report path body
      pure (Just m)

-- A root-declared nominal type changes its runtime tid with unit hash,
-- even when its written constructor shape is identical. Structural
-- records keep their field-based identity; imported nominals already
-- carry their pinned unit qualification.
emitAcceptedInterfaces ::
  CompileArguments ->
  String ->
  [STop] ->
  [(Name, String)] ->
  [ModExport] ->
  [(Name, Type)] ->
  S.Set Name ->
  ([(Name, String)] -> IO ()) ->
  IO (Name -> Name)
emitAcceptedInterfaces opts rootHash root' rootAliases exports interfaces rootBinds accepted = do
  let rootNominals = S.fromList [n | TType n _ _ _ <- root']
      interfaceName n = if S.member n rootNominals then n ++ "@" ++ rootHash else n
  if oLib opts
    then case lookup "Lib" rootAliases of
      Nothing -> hPutStrLn stderr "checked interface: missing library identity" >> exitFailure
      Just h -> do
        let byName = M.fromList interfaces
            missing = [meName e | e <- exports, meHash e == h, M.notMember (meQual e) byName]
            public = [(meName e, t) | e <- exports, meHash e == h,
                                     Just t <- [M.lookup (meQual e) byName]]
        unless (null missing) $ hPutStrLn stderr ("checked interface: missing inferred exports: " ++ unwords missing) >> exitFailure
        accepted [(n, canonicalTypeWith id t) | (n, t) <- public]
    else accepted [(n, canonicalTypeWith interfaceName t) | (n, t) <- interfaces, S.member n rootBinds]
  pure interfaceName
