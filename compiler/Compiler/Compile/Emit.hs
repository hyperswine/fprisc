{-# LANGUAGE LambdaCase #-}
-- Intent: Native emission driver (`emitNative`). Bridges the checked program
-- to per-unit assembly output: computes an executable-stamp cache key so
-- compiler rebuilds invalidate stale units, prunes unreachable prelude and
-- dependency definitions unless the image's module table is read reflectively,
-- runs `linkAndOptimize`, emits cached units and C export adapters, and
-- enforces optional stack/heap admission budgets.
module Compiler.Compile.Emit
  ( EmitInputs (..),
    emitNative,
  )
where

import Core.Reachability (reachableFrom)
import Arc (arcExterns, UnitMode(..), lowerUnitWithEntries)
import Codegen
  ( Emission (..),
    NativeMode (..),
    codegenRev,
    NativeInput(..), emitNativeUnit,
    externals,
    productBackendWidth,
    tgtName, tgtArc, tgtPolicy, tgtNative,
  )
import qualified Codegen as Backend (tgtW)
import Codegen.Export.Plan (FloatABI (..))
import qualified Codegen.Export.Plan as Adapter
import qualified Diagnostic.JSON as JSON
import qualified Compiler.SHA256 as SHA256
import qualified Codegen.Heap as Heap
import Codegen.Selected (CodeSymbol (..))
import qualified Codegen.Stack as Stack
import Codegen.Target.Common (dataSyntax, functionSymbol)
import Codegen.Target.RV.Export (LoweredAdapter, loweredHeap, loweredStack, lowerAdapter, lowerWord32, adapterAssembly)
import Compiler.CommandLine (CompileArguments (..), nativeQosTarget, usesRawAbi)
import Compiler.Compile.Link (linkAndOptimize)
import Codegen.Policy (Policy (..), Profile (..))
import Compiler.Compile.Support (arities, bindNames, fst3, nativeSummary, phaseTime, writeWhole)
import Compiler.Compile.Tables (renderRootTables)
import Compiler.Compile.Target (TargetConfig (..), buildTargetConfig)
import Compiler.Compile.TypedReport (checkBuiltinWidth, directCheck, prepareTypedInput, reportTurns, reportTypedLowering)
import Compiler.DataLayout (FieldStore, constructorStubs)
import qualified Compiler.CallableReport as CallableReport
import qualified Compiler.Native.Core as NativeCore
import qualified Compiler.Native.Exports as Exports
import qualified Compiler.Native.Imports as NativeImports
import qualified Compiler.Native.Linked as Linked
import qualified Compiler.Native.TypedLowering as TypedLowering
import qualified Compiler.Native.Regions as Regions
import qualified Compiler.Native.Representation as NativeRep
import qualified Compiler.Options as Options
import qualified Compiler.Remarks as Remarks
import Control.Monad (forM, forM_, unless, when)
import Core.CacheIdentity (CallArities (..), coreCacheIdentityWithProducts)
import Core.Opt.ProductParameters (withImportedVariantResults, withoutVariantResults)
import Core.Syntax (Name, Prog, definitionReferences, programReferences)
import Core.Typed.Callback (CallbackMode (..))
import qualified Core.VectorRead as VectorRead
import Data.List (isPrefixOf)
import qualified Data.List as List
import Data.IORef (modifyIORef, newIORef, readIORef)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import qualified Data.Set as S
import qualified Data.ByteString as BS
import qualified Data.Text.Encoding as TE
import qualified Data.Text as T
import qualified Diagnostic.Remark as Remark
import Frontend.Desugar.Typed (CheckedPlans, CheckedUnit, SourceSelection, checkedCallArities, checkedUnitTops, selectCheckedUnit)
import Frontend.Syntax (SExpr (..), SGuard (..), SPat (..), STop (..), SStmt (..), Seg (..))
import Frontend.Traverse (stripPosTops)
import Infer (builtinEnv, canonicalTypeWith)
import Modules (ModExport (..), hashAST)
import Core.Opt.LocalNames (localNames)
import Core.Analysis (qualifyPrivate)
import Precond (PreNote, PreTable, checkedName)
import Safety (Measure (..), MeasureKind (..), entryFacts, linearMaximum)
import Compiler.Fingerprint (compilerFingerprint)
import System.Directory (makeAbsolute, createDirectoryIfMissing, doesFileExist)
import System.Exit (exitFailure)
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.IO (hPutStrLn, stderr)
import Type.Syntax (Scheme (..), Type (..))
import qualified Wcet.Facts as Wcet
import Codegen.Target.Common (PathFacts (..), functionSymbol)

data EmitInputs = EmitInputs
  { eiOpts :: CompileArguments,
    eiCodegen :: Options.CodegenOptions,
    eiDiagnostic :: Options.DiagnosticOptions,
    eiTraceInputs :: ([(Name,String)], [PreNote]),
    eiRemarkMode :: Remark.Mode,
    eiStackBudget :: Maybe Integer,
    eiHeapBudget :: Maybe Integer,
    eiOut :: FilePath,
    eiSources :: M.Map FilePath String,
    eiAnchors :: M.Map Name (FilePath, Int),
    eiExports :: [ModExport],
    eiPreTab :: PreTable,
    eiInterfaces :: [(Name, Type)],
    eiInterfaceName :: Name -> Name,
    eiMeasures :: M.Map Name Measure,
    eiTops :: [STop],
    eiTops0RL :: [STop],
    eiDefinitionArities :: M.Map Name Int,
    eiPreludeTops :: [STop],
    eiForeignTops :: [STop],
    eiPreludeE' :: [STop],
    eiPreludeHash :: String,
    eiRoot' :: [STop],
    eiRoot'' :: [STop],
    eiRootHash :: String,
    eiUnits' :: [(String, [STop])],
    eiCheckedLowering :: CheckedPlans,
    eiConsAll :: M.Map Name (Int, Int, Int),
    eiShapes :: M.Map [Name] Int,
    eiRawAll :: M.Map (Int, Int) (Integer, Integer, Integer),
    eiFieldStores :: M.Map Name [(Int, FieldStore)],
    eiPreludeEmitted :: Bool,
    eiUnitsEmitted :: Bool,
    eiAllCons :: S.Set Name,
    eiRootCons :: S.Set Name,
    eiRootElided :: S.Set Name,
    eiPreludeCons :: S.Set Name,
    eiPreludeElided :: S.Set Name,
    eiUnitConsOf :: String -> S.Set Name,
    eiUnitElided :: String -> S.Set Name,
    eiPinnedTypeSpec :: S.Set Name,
    eiCallbackMode :: CallbackMode,
    eiCompileSelected :: String -> CallbackMode -> Either String SourceSelection -> NativeCore.NativeCore,
    eiSelectRoot :: S.Set Name -> Either String SourceSelection,
    eiNativeUnit :: String -> S.Set Name -> CheckedUnit -> NativeCore.NativeCore,
    eiPrepareRegions :: NativeCore.NativeCore -> Regions.Program
  }

emitNative :: EmitInputs -> IO ()
emitNative ei = do
  compilerStamp <- compilerFingerprint
  -- the path facts of the units, in the order emitted (--wcet-facts)
  unitPaths <- newIORef []
  let opts = eiOpts ei
      codegen = eiCodegen ei
      diagnostic = eiDiagnostic ei
      remarkMode = eiRemarkMode ei
      stackBudget = eiStackBudget ei
      heapBudget = eiHeapBudget ei
      out = eiOut ei
      sources = eiSources ei
      anchors = eiAnchors ei
      exports = eiExports ei
      preTab = eiPreTab ei
      interfaces = eiInterfaces ei
      interfaceName = eiInterfaceName ei
      tops = eiTops ei
      tops0RL = eiTops0RL ei
      definitionArities = eiDefinitionArities ei
      preludeTops = eiPreludeTops ei
      foreignTops = eiForeignTops ei
      preludeE' = eiPreludeE' ei
      preludeHash = eiPreludeHash ei
      root' = eiRoot' ei
      root'' = eiRoot'' ei
      rootHash = eiRootHash ei
      units' = eiUnits' ei
      checkedLowering = eiCheckedLowering ei
      consAll = eiConsAll ei
      shapes = eiShapes ei
      rawAll = eiRawAll ei
      storesAll = eiFieldStores ei
      preludeEmitted = eiPreludeEmitted ei
      unitsEmitted = eiUnitsEmitted ei
      allCons = eiAllCons ei
      rootCons = eiRootCons ei
      rootElided = eiRootElided ei
      preludeCons = eiPreludeCons ei
      preludeElided = eiPreludeElided ei
      unitConsOf = eiUnitConsOf ei
      unitElided = eiUnitElided ei
      pinnedTypeSpec = eiPinnedTypeSpec ei
      callbackMode = eiCallbackMode ei
      compileSelected = eiCompileSelected ei
      selectRoot = eiSelectRoot ei
      nativeUnit = eiNativeUnit ei
      prepareRegions = eiPrepareRegions ei
      timed = phaseTime (Options.diagTimings diagnostic)
      owned uts = either error id (selectCheckedUnit checkedLowering (bindNames uts))
      preludeChecked = owned preludeE'
      -- The builtin profile links the prelude unit into an image with no room
      -- to spare, so it emits only the prelude definitions the program
      -- reaches, by the rule imported units follow on Base: source edges,
      -- then a fixpoint over native references
      -- (docs/2026-12-09-BUILTIN-PRELUDE.md). Its imported units are emitted
      -- whole (pruneEligible below), so they are seeds and do not depend on
      -- this. Every other build keeps the whole prelude unit, shared and
      -- cached across programs.
      prunePrelude = preludeEmitted && oBuiltin opts
      preludeKept = if prunePrelude then keepIn keptPreludeNames preludeE' else preludeE'
      preludeNative
        | prunePrelude = keptPreludeNative
        | otherwise = nativeUnit ("prelude." ++ preludeHash) preludeCons preludeChecked
      preludeDefs = S.fromList [n | TBind n _ _ _ <- preludeE']
      preludeRefs core = programReferences (NativeCore.nativeProgram core) `S.intersection` preludeDefs
      preludeEdges = M.fromListWith S.union [(n, topNames t `S.intersection` preludeDefs) | t@(TBind n _ _ _) <- checkedUnitTops preludeChecked]
      preludeSeeds = S.unions (preludeRefs rootNative : [preludeRefs (unitNative h unit) | (h, _, unit) <- checkedUnits])
      (keptPreludeNames, keptPreludeNative) = settlePrelude (reach preludeEdges S.empty (S.toList preludeSeeds))
      settlePrelude used =
        let lowered = nativeUnit ("prelude." ++ preludeHash) preludeCons (owned (keepIn used preludeE'))
            missing = preludeRefs lowered S.\\ used
         in if S.null missing then (used, lowered) else settlePrelude (reach preludeEdges used (S.toList missing))
      checkedUnits = [(h, uts, owned uts) | (h, uts) <- usedUnits]
      -- Imported units emit only the definitions the program can reach
      -- (docs/2026-11-25-USED-DEFINITIONS.md). Checking, preconditions,
      -- safety, measures and cost bounds all ran on the whole merged
      -- program; only native emission is narrowed. The unit cache stays sound
      -- because each unit file is keyed on the core identity of exactly the
      -- definitions it emits (emitUnit's -c... component).
      pruneEligible = unitsEmitted && not (usesRawAbi opts || oBuiltin opts || oLib opts || oPlugin opts)
      pruneUnits = pruneEligible && not reflective
      -- The image's module table (fpr_modtab) lists every unit export so that
      -- Mod.resolve / Mod.find and the row readers can reach them by name at
      -- run time. A program that can reach any row reader keeps the complete
      -- table, and so every definition; otherwise its table lists only the
      -- emitted exports, and nothing can observe the difference.
      -- See findImageTableReaders.
      reflective = pruneEligible && not (null imageTableReaders)
      imageTableReaders = findImageTableReaders nativeGraph nativeReach
      nativeGraph =
        M.unions
          ( edgesOf rootNative
              : [edgesOf preludeNative | preludeEmitted]
              ++ map edgesOf (M.elems usedNative)
          )
      edgesOf core = M.map definitionReferences (NativeCore.nativeProgram core)
      nativeReach = reach nativeGraph S.empty (M.keys (NativeCore.nativeProgram rootNative))
      prunedNames = if pruneUnits then allUnitDefs S.\\ usedUnitNames else S.empty
      usedUnits
        | pruneUnits = [(h, keepIn usedUnitNames uts) | (h, uts) <- units']
        | otherwise = units'
      allUnitDefs = S.fromList [n | (_, uts) <- units', TBind n _ _ _ <- uts]
      unitEdges = buildUnitReachEdges units' owned allUnitDefs
      nativeRefs core = programReferences (NativeCore.nativeProgram core) `S.intersection` allUnitDefs
      reach graph = reachableFrom (\n -> S.toList (M.findWithDefault S.empty n graph))
      -- Roots: what the root and prelude artifacts reference after native
      -- lowering. Then a fixpoint over the lowered units themselves, so a
      -- reference introduced by desugaring or specialization (not spelled in
      -- the source) still keeps its target.
      seedNames =
        nativeRefs rootNative
          `S.union` (if preludeEmitted then nativeRefs preludeNative else S.empty)
      (usedUnitNames, usedNative) = settle (reach unitEdges S.empty (S.toList seedNames))
      settle used =
        let lowered = M.fromList [(h, nativeUnit ("unit." ++ h) (unitConsOf h) (owned (keepIn used uts))) | (h, uts) <- units']
            missing = S.unions (map nativeRefs (M.elems lowered)) S.\\ used
         in if S.null missing then (used, lowered) else settle (reach unitEdges used (S.toList missing))
      keepIn used uts = [t | t <- uts, case t of TBind n _ _ _ -> S.member n used; _ -> True]
      unitNative h unit
        | pruneUnits = usedNative M.! h
        | otherwise = nativeUnit ("unit." ++ h) (unitConsOf h) unit
      reportTurnsOf = reportTurns opts codegen diagnostic
      typedLowering = reportTypedLowering
      checkWidth = checkBuiltinWidth opts
      -- Checked entries can be owned by the root (including contracts
      -- added to prelude functions). Every unit also needs the physical
      -- arity of any checked global it references, including root entries.
      checkedExt = M.filterWithKey (\n _ -> "$precond" `isPrefixOf` n) definitionArities
      sourceExt = M.union checkedExt (checkedCallArities checkedLowering)
      extFor = M.union (if usesRawAbi opts then arcExterns else M.empty) sourceExt
      halAr = buildHalArities (oBase opts) preludeE' units' root'
      contracts = [(n,t) | t@(TSig n _ _) <- tops, M.member n preTab]
      targetCfg = buildTargetConfig opts codegen diagnostic heapBudget halAr compilerStamp
      tgt = tcTarget targetCfg
      irPolicy = tgtPolicy tgt
      backend = nmBackend (tgtNative tgt)
      tname = tcTargetName targetCfg
      tag = tcCacheTag targetCfg
      rvv = tcRvv targetCfg
      moduleFinal = tcModuleFinal targetCfg
      spec = True
      unitDir = takeDirectory out </> "units"
      own arc prog = case arc of
        Nothing -> do p <- dumpCoreIfRequested diagnostic prog; pure (p, M.empty)
        Just (signatures, layouts, _) -> do
          let mode = if oRaw opts then RawUnit else OwnedUnit
              capacity = if Options.cgPairReturns codegen then productBackendWidth backend else 0
          (lowered, declined, entries) <- either (\e -> hPutStrLn stderr e >> exitFailure) pure
            (lowerUnitWithEntries mode capacity layouts (Options.cgTypeSpec codegen) pinnedTypeSpec
              (M.restrictKeys signatures (M.keysSet prog)) prog)
          when (remarkMode `elem` [Remark.Hot, Remark.All, Remark.JSON]) $
            forM_ declined $ \(fn, why) ->
              hPutStrLn stderr ("remark[type-spec] " ++ fn ++ ": " ++ why)
          p <- dumpCoreIfRequested diagnostic lowered
          pure (p, entries)
      resultProducts placed = (if Options.cgTypeSpec codegen && (oBase opts || (nativeQosTarget opts && Options.cgQosNativeOpt codegen)) then id else withoutVariantResults) (Regions.resultProductParameters placed)
      mono products ns ext p = if not (Options.cgSpecialize codegen) || usesRawAbi opts then (p, products) else localNames products importedPrivateNames ns ext p
      rootNames = S.fromList [fst3 b | b@(TBind {}) <- root']
      rootLoweredNames = bindNames root''
      unitNames = S.fromList (concat [[fst3 b | b@(TBind {}) <- uts] | (_, uts) <- units'])
      preludeNames = bindNames preludeE'
      rootOwners
        | usesRawAbi opts = arcOwners
        | otherwise = S.filter (\n -> S.member n rootLoweredNames ||
            (S.notMember n unitNames && S.notMember n preludeNames)) (M.keysSet definitionArities)
      rootNative
        | usesRawAbi opts = arcNative
        | otherwise = compileSelected ("root." ++ rootHash) PreserveCallbacks (selectRoot rootOwners)
      -- Under the raw ABI the root is the whole program (Compile.hs), but of
      -- the prelude it owns only what the program reaches, by the fixpoint
      -- the builtin prelude unit uses. A raw image is an allocator or a
      -- library with an allocation-free ABI: it must not carry the rest, and
      -- an unreached prelude type (Wire) may have no layout under that ABI
      -- (docs/2026-12-09-BUILTIN-PRELUDE.md).
      preludeOnly = preludeNames `S.difference` rootLoweredNames
      (arcOwners, arcNative) = settleArc (M.keysSet definitionArities `S.difference` preludeOnly)
      settleArc owners =
        let native' = compileSelected ("root." ++ rootHash) PreserveCallbacks (selectRoot owners)
            missing = (programReferences (NativeCore.nativeProgram native') `S.intersection` preludeOnly) S.\\ owners
         in if S.null missing then (owners, native') else settleArc (reach preludeEdges owners (S.toList missing))
      artifactResults =
        Linked.artifact
          Linked.RootArtifact
          (if usesRawAbi opts then M.keysSet (NativeCore.nativeProgram rootNative) else bindNames root'' `S.union` rootCons)
          (if usesRawAbi opts then S.empty else rootElided)
          rootNative
          : [ Linked.artifact
                (Linked.PreludeArtifact preludeHash)
                (bindNames preludeKept `S.union` preludeCons)
                preludeElided
                preludeNative
              | preludeEmitted
            ]
          ++ [ Linked.artifact
                 (Linked.DependencyArtifact h)
                 (bindNames uts `S.union` unitConsOf h)
                 (unitElided h)
                 (unitNative h unit)
               | (h, uts, unit) <- checkedUnits,
                 unitsEmitted
             ]
      -- Only checked private twins may use a0/a1 on native RV32.
      -- Public symbols and raw units keep the tagged single-result ABI.
      typedProductWidth
        | not (Options.cgPairReturns codegen) || usesRawAbi opts = 0
        | nativeQosTarget opts && Options.cgQosNativeOpt codegen, polProfile irPolicy == Rv32 = 2
        | Backend.tgtW (oTarget opts) == 8 && polProfile irPolicy == HostedBase = productBackendWidth backend
        | otherwise = 0
      -- Region placement, in the link pipeline: the plan is made on the
      -- program as it stands after the field workers, its call regions go
      -- into the checked code, and the plan is settled on the linked
      -- program below (regionArtifacts).
      regionOptions =
        Regions.Options
          (Options.cgLoopRegions codegen)
          (Options.cgCallRegions codegen)
          True
          (if oQosApp opts || oBuiltin opts then Nothing else Options.cgPersistentLoop codegen)
          (Backend.tgtW (oTarget opts) == 8)
      planRegions program
        | oBuiltin opts || usesRawAbi opts || not (Options.cgReceiveTurns codegen) = pure (program, Nothing)
        | otherwise = do
            inputs <- traverse (Regions.prepare . Linked.artifactCore) (Linked.linkedArtifacts program)
            plans <- Regions.planPrograms regionOptions (eiMeasures ei) inputs
            regioned <-
              Linked.callRegionsLinked
                (\key -> let plan = plans M.! key in (Regions.planArities plan, Regions.planCallTargets plan, Regions.planMembers plan))
                program
            pure (regioned, Just plans)
      -- the widths whose cheap local products stay in registers (the rule the
      -- erased optimizer had, hence the name)
      erasedPairs =
        Options.cgPairReturns codegen && Backend.tgtW (oTarget opts) == 8 && not (usesRawAbi opts)
          && polProfile irPolicy == HostedBase && productBackendWidth backend >= 2
      -- 64-bit, fuelled, not ARC
      typedReuse
        | Options.cgReuse codegen && Backend.tgtW (oTarget opts) == 8 && not (oBuiltin opts) && not (usesRawAbi opts) =
            Just (loopMembers, \n -> erasedPairs && n >= 2 && n <= 8)
        | otherwise = Nothing
      loopMembers = maybe S.empty (S.unions . map Regions.planMembers . M.elems)
      linkedResult = linkAndOptimize opts codegen irPolicy remarkMode callbackMode (typedProductWidth, loopMembers) planRegions typedReuse artifactResults
      (linked, regionPlans, fusionNotes, trmcNotes) = either error id linkedResult
      declarationsResult = do
        (verified, _, _, _) <- linkedResult
        base <- NativeImports.codeDeclarations verified
        NativeImports.withRegions typedRegionPrograms base
      declarations = either error id declarationsResult
      artifactOf key = Linked.linkedArtifacts linked M.! key
      artifactRaw = prepareRegions . Linked.artifactCore
      regionInputs = M.map artifactRaw (Linked.linkedArtifacts linked)
      regionArtifacts = case regionPlans of
        Nothing -> M.map Regions.bypass regionInputs
        Just plans -> either error id (M.traverseWithKey (\key input -> Regions.settle (plans M.! key) input) regionInputs)
      typedRegionPrograms = M.mapMaybe Regions.resultTyped regionArtifacts
      artifactRegions key = regionArtifacts M.! key
      typedInput here prepared ext =
        let local = NativeImports.readyProgram prepared `M.union` NativeImports.readyTemplates prepared
            homeNames = M.keysSet (Regions.resultProgram (artifactRegions here))
            byOwner = M.fromListWith S.union
              [(NativeImports.declarationHome entry, S.singleton n)
              | (n, entry) <- M.toList (M.restrictKeys (NativeImports.readyImports prepared)
                  (M.keysSet (NativeImports.readyTemplates prepared)))]
            forOwner key names = prepareTypedInput linkedTgt (artifactRegions key) names ext local
            elided = Linked.artifactElided (artifactOf here) `S.intersection` homeNames
            (report, placed) = forOwner here (homeNames `S.difference` elided)
            extraOwners = if S.null elided then byOwner else M.insert here elided byOwner
            builders = M.unions (TypedLowering.loweredBuilders report :
              [TypedLowering.loweredBuilders (fst (forOwner key names)) | (key, names) <- M.toList extraOwners])
            source | tgtArc linkedTgt = OwnershipProgram
                   | otherwise = CheckedFunctions builders placed
        in (report, source)
      ready entries templates key exps prog =
        either (\reason -> hPutStrLn stderr reason >> exitFailure) pure (NativeImports.prepareEmissionWithEntries entries templates declarations key exps prog)
      importedPrivateNames =
        S.unions
          [ NativeImports.preservedCode declarations key
            | key <- M.keys (Linked.linkedArtifacts linked),
              key /= Linked.RootArtifact
          ]
      linkedTgt = tgt
      importedCore =
        M.unions
          [ qualifyPrivate
              (prefix key)
              (Linked.artifactExports a `S.union` allCons `S.union` NativeImports.preservedCode declarations key)
              (Regions.resultProgram (artifactRegions key))
            | (key, a) <- M.toList (Linked.linkedArtifacts linked),
              key /= Linked.RootArtifact
          ]
      prefix (Linked.PreludeArtifact h) = "$specaux.p" ++ take 12 h ++ "."
      prefix (Linked.DependencyArtifact h) = "$specaux.u" ++ take 12 h ++ "."
      prefix Linked.RootArtifact = error "native link: root is not an imported artifact"
      applyReport = writeApplyReport diagnostic opts
      erasedConstructorStubs = constructorStubs consAll storesAll
      emitUnit pathBase ext artifact = do
        let placed = artifactRegions (Linked.artifactId artifact)
            exps = Linked.artifactExports artifact
            elide = Linked.artifactElided artifact
            unitProgram = Regions.resultProgram placed
            unitProducts = resultProducts placed
            -- Checked wrappers carry the underlying function after the dot.
            -- Keep contracts of all definitions and all references, including
            -- elided stubs. Unrelated signatures cannot affect this unit.
            names = M.keysSet unitProgram `S.union` programReferences unitProgram
            checked = S.fromList [drop 1 (dropWhile (/= '.') n) | n <- S.toList names, "$precond" `isPrefixOf` n]
            contractHash = hashAST [t | (n,t) <- contracts, S.member n names || S.member n checked]
            path =
              pathBase
                ++ "-c"
                ++ coreCacheIdentityWithProducts unitProducts S.empty elide (CallArities ext halAr) unitProgram
                ++ "-"
                ++ tag contractHash
                ++ ".s"
        reportTurnsOf placed
        checkWidth unitProgram
        let dumpRequested = case Options.diagCore diagnostic of
              Nothing -> False
              Just want -> any ((== want) . takeWhile (/= '@')) (M.keys unitProgram)
        cached <- if oStackReport opts || isJust (oWcetFacts opts) || dumpRequested then pure False else doesFileExist path
        if cached
          then do
            when (Options.diagApply diagnostic || isJust (oCallables opts)) (readFile path >>= applyReport (takeFileName path))
            pure (path, "cached")
          else do
            let (specialized, productParameters) = mono unitProducts (takeFileName path) M.empty unitProgram
            prog <- dumpCoreIfRequested diagnostic specialized
            prepared <- ready M.empty M.empty (Linked.artifactId artifact) exps (prog `M.union` erasedConstructorStubs prog)
            let unitExt = NativeImports.importArities prepared `M.union` ext
            let (lowered, nativeInput) = typedInput (Linked.artifactId artifact) prepared unitExt
            let emission =
                  emitNativeUnit [] nativeInput
                    productParameters
                    (NativeImports.readyTemplates prepared)
                    linkedTgt
                    rvv
                    spec
                    []
                    unitExt
                    (NativeImports.readySymbols prepared)
                    elide
                    (NativeImports.readyProgram prepared)
                vnotes = emNotes emission
                asm = moduleFinal (unlines (["# typed IR: no translation"] ++ emNative emission ++ emData emission))
            let packed = T.pack asm
            T.length packed `seq` directCheck ("unit " ++ takeFileName path) emission
            mapM_ putStrLn vnotes
            when (isJust (oWcetFacts opts)) $ modifyIORef unitPaths (++ emPaths emission)
            typedLowering lowered (takeFileName path) emission
            writeWhole path (T.unpack packed)
            nativeSummary (Options.diagNativeInsns diagnostic) ("unit " ++ takeFileName path) (emInstructionReports emission)
            applyReport (takeFileName path) (T.unpack packed)
            let count = M.size prog
            count `seq` pure (path, show count ++ " supercombinators")
  arc <- timed "link-and-opt" $ do
    either (\reason -> hPutStrLn stderr reason >> exitFailure) (const (pure ())) linkedResult
    when (isJust (oCallables opts)) (CallableReport.writeReport (oCallables opts == Just "json") anchors linked)
    when (remarkMode `elem` [Remark.Hot, Remark.All]) (mapM_ (hPutStrLn stderr) trmcNotes)
    let cores = map Linked.artifactCore (M.elems (Linked.linkedArtifacts linked))
        remarks = Remarks.collect cores (M.elems regionArtifacts) fusionNotes
    case remarkMode of
      Remark.Trace name -> Remarks.traceFunction name sources anchors (eiTraceInputs ei)
        typedProductWidth (callbackMode == SpecializeCallbacks) cores remarks
      _ -> Remarks.writeRemarks remarkMode sources anchors remarks
    either (\reason -> hPutStrLn stderr reason >> exitFailure) (const (pure ())) declarationsResult
    if usesRawAbi opts
      then either (\reason -> hPutStrLn stderr reason >> exitFailure) (pure . Just)
        (NativeRep.prepareFor (Linked.artifactCore (artifactOf Linked.RootArtifact)))
      else pure Nothing
  let rootProgRaw = maybe (Regions.resultProgram (artifactRegions Linked.RootArtifact)) (\(_, _, p) -> p) arc
  createDirectoryIfMissing True unitDir
  preludeOut <- timed "emit-prelude" $
    if usesRawAbi opts || null preludeTops
      then pure []
      else do
        r <- emitUnit (unitDir </> ("prelude-" ++ take 12 preludeHash)) extFor (artifactOf (Linked.PreludeArtifact preludeHash))
        pure [r]
  let shapesHash = hashAST [TShape (concat fs) [] | fs <- M.keys shapes]
      -- With FPR_TIMINGS each dependency unit gets its own line (and its allocation
      -- under +RTS -T): units are emitted whole, so this is where a std module's
      -- size shows up in a program's compile cost.
      unitLabel h uts = let names = [n | TBind n _ _ _ <- uts] in "unit " ++ take 12 h ++ " (" ++ show (length names) ++ " definitions" ++ concatMap (", first " ++) (take 1 names) ++ ")"
  unitOuts <- timed "emit-units" $ forM (if usesRawAbi opts then [] else checkedUnits) $ \(h, uts, _) ->
    timed (unitLabel h uts) $ emitUnit
      (unitDir </> ("u-" ++ take 12 h ++ "-p" ++ take 8 preludeHash ++ "-s" ++ take 8 shapesHash))
      extFor
      (artifactOf (Linked.DependencyArtifact h))
  let checkedTarget n = if M.member n preTab then checkedName n 0 else n
  imageExports <- prepareImageExports opts preludeHash rootHash tname foreignTops tops preTab interfaces interfaceName rootNames rootOwners definitionArities extFor exports prunedNames root'
  when (oBuiltin opts && not (usesRawAbi opts) && M.member "machineInterrupt" rootProgRaw) $ do
    hPutStrLn stderr "machineInterrupt requires --raw (the raw, allocation-free handler ABI)"
    exitFailure
  let wordType = if tgtName tgt == "rv32" then "I32" else "I64"
      wordRoots = [n | n <- M.keys rootProgRaw, takeWhile (/= '@') n `elem` map fst (oExports opts)]
      wordLive = reach (M.map definitionReferences rootProgRaw) S.empty wordRoots
  (wordProg,wordImports) <- if oWordABI opts
    then either (\why -> hPutStrLn stderr why >> exitFailure) pure
         (Exports.wordProgram wordType tops0RL foreignTops (oExports opts) (M.restrictKeys rootProgRaw wordLive))
    else pure (rootProgRaw,[])
  checkWidth wordProg
  reportTurnsOf (artifactRegions Linked.RootArtifact)
  let importedTemplates = if Options.cgSpecialize codegen && not (usesRawAbi opts) then importedCore else M.empty
      boundarySignatures = maybe M.empty (\(signatures, _, _) -> signatures) arc
      prepareBoundary
        | oWordABI opts = Exports.prepareWordExports wordType
        | usesRawAbi opts && not (oRaw opts) = Exports.prepareUniformExportsWith boundarySignatures
        | otherwise = Exports.prepareExports
  checkedExports <-
    case prepareBoundary
      (if oHardFloat opts then HardFloat else SoftFloat)
      (oExports opts)
      tops0RL
      (M.map (length . fst) rootProgRaw)
      (functionSymbol . checkedTarget) of
      Left err -> hPutStrLn stderr ("export " ++ Exports.exportSource err ++ ": " ++ Exports.exportMessage err) >> exitFailure
      Right checked -> pure checked
  let rootFacts =
        withImportedVariantResults
          importedTemplates
          [resultProducts placed | (key, placed) <- M.toList regionArtifacts, key /= Linked.RootArtifact]
          (resultProducts (artifactRegions Linked.RootArtifact))
      (rootSpecialized, rootProductParameters) = mono rootFacts ("root" ++ take 12 rootHash) importedTemplates rootProgRaw
      borrowed = M.restrictKeys importedTemplates importedPrivateNames
  (rootProg, physicalEntries) <- if oWordABI opts
    then own Nothing wordProg
    else own arc rootSpecialized
  rootReady <-
    ready physicalEntries
      borrowed
      Linked.RootArtifact
      (if usesRawAbi opts then M.keysSet rootProg else Linked.artifactExports (artifactOf Linked.RootArtifact))
      -- A word library has no constructors. Even an unreachable stub
      -- would leave a spurious dependency on the managed allocator.
      (if oWordABI opts then rootProg else rootProg `M.union` erasedConstructorStubs rootProg)
  let rootExt = M.fromList wordImports `M.union` NativeImports.importArities rootReady `M.union` extFor
      (rootLowered, rootInput) = typedInput Linked.RootArtifact rootReady rootExt
      lowerExport = if oWordABI opts && tgtName tgt == "rv32" then lowerWord32 else lowerAdapter
      adapters = map (lowerExport . Exports.exportAdapter) checkedExports
      adapterFrames = map loweredStack adapters
      publicEntries = map Stack.frameSymbol adapterFrames
      rootEmission =
        emitNativeUnit adapterFrames rootInput
          rootProductParameters
          (NativeImports.readyTemplates rootReady)
          linkedTgt
          rvv
          spec
          (if oWordABI opts then [] else imageExports)
          rootExt
          (NativeImports.readySymbols rootReady)
          (Linked.artifactElided (artifactOf Linked.RootArtifact))
          (NativeImports.readyProgram rootReady)
      stackProof = emStackEvidence rootEmission
      callbackNotes = Stack.evidenceLines stackProof publicEntries
  mapM_ (putStrLn . Exports.exportDescription) checkedExports
  let dir = if tgtName tgt == "rv32" then ".word" else ".quad"
      rootTables = renderRootTables (oBuiltin opts) (oLib opts) (oPlugin opts) dir consAll shapes rawAll
      rootAsm =
        moduleFinal
          ( unlines
              ( ["# typed IR: no translation"]
                  ++ emNative rootEmission
                  ++ emData rootEmission
                  ++ dataSyntax (tcDirectFormat targetCfg) rootTables
              )
          )
          ++ unlines (concatMap adapterAssembly adapters ++ callbackNotes)
  directCheck "root" rootEmission
  -- the budgets are admitted before the root's notes and reports are printed:
  -- a refused budget prints only its error
  admitBudgetsAndWrite opts diagnostic out (tgtName tgt) stackBudget heapBudget checkedExports adapters publicEntries stackProof rootEmission rootAsm
    (mapM_ putStrLn (emNotes rootEmission) >> typedLowering rootLowered "root" rootEmission >> applyReport "root" rootAsm)
  nativeSummary (Options.diagNativeInsns diagnostic) "root" (emInstructionReports rootEmission)
  forM_ (oWcetFacts opts) $ \file -> do
    units <- readIORef unitPaths
    writeFile file (Wcet.renderFacts (wcetFacts (eiMeasures ei) preTab tops interfaces (emPaths rootEmission) units))
  writeFile (out ++ ".units") (unlines (map fst (preludeOut ++ unitOuts)))
  writeFile (out ++ ".abirev") (show codegenRev)
  when (oWordABI opts) $ do
    let entry checked = let plan = Adapter.adapterPlan (Exports.exportAdapter checked)
                            Adapter.CExportSymbol public = Adapter.adapterPublic plan
                        in unwords ["export",public,show (length (Adapter.adapterArguments plan))]
    writeFile (out ++ ".wordabi") $ unlines $
      ["fpr-raw-" ++ tgtName tgt ++ "-v1"] ++ map entry checkedExports ++
      [unwords ["import",functionSymbol n,show k] | (n,k) <- wordImports]
  forM_ (oDepfile opts) (writeDepfile out sources (oManifest opts))
  if oWordABI opts
    then putStrLn ("wrote " ++ out ++ " and " ++ out ++ ".wordabi (" ++ show (length checkedExports)
                   ++ " word exports, " ++ show (length wordImports) ++ " word imports)")
    else logEmissionSummary out preludeOut unitOuts pruneEligible reflective imageTableReaders allUnitDefs usedUnitNames rootProg imageExports extFor

-- Helpers

-- The facts file of --wcet-facts (Wcet.Facts): the root's functions, then
-- the units'. Signatures, preconditions and measures are the source's.
wcetFacts :: M.Map Name Measure -> PreTable -> [STop] -> [(Name, Type)] -> [(Name, PathFacts, Bool)] -> [(Name, PathFacts, Bool)] -> Wcet.Facts
wcetFacts measures preTab tops interfaces root units = Wcet.Facts (map (function True) root ++ map (function False) units)
  where
    types = M.fromList interfaces
    function isRoot (n, paths, big) = Wcet.FunctionFacts
      { Wcet.ffName = n,
        Wcet.ffSymbol = functionSymbol n,
        Wcet.ffRoot = isRoot,
        Wcet.ffParameters = zipWith Wcet.Parameter (names ++ map (("_" ++) . show) [length names + 1 ..]) (map plain arguments),
        Wcet.ffResult = result >>= plain,
        Wcet.ffPrecondition = any isJust (M.findWithDefault [] n preTab),
        Wcet.ffMeasure = measure,
        Wcet.ffRare = [Wcet.Rare l c e | (l, c, e) <- pfRare paths],
        Wcet.ffSmallCalls = pfSmallCalls paths,
        Wcet.ffSelfLoop = pfSelfLoop paths,
        Wcet.ffBigLiteral = big }
      where
        facts = entryFacts tops n
        (arguments, result) = maybe ([], Nothing) (spine []) (M.lookup n types)
        names = take (length arguments) (parameterNames n)
        measure = case M.lookup n measures of
          Just m | MLinear cs k <- mKind m ->
            Just (Wcet.LoopMeasure (M.toList cs) k (mStep m) (mFloor m) (linearMaximum facts (cs, k)))
          _ -> Nothing
    spine acc = \case TFn a b -> spine (a : acc) b; t -> (reverse acc, Just t)
    plain = \case TC c -> Just c; _ -> Nothing
    parameterNames n = concat (take 1 [zipWith patternName [1 :: Int ..] ps | TBind n' ps _ _ <- tops, n' == n])
    patternName i = \case PVar v -> v; PSig v _ -> v; _ -> "_" ++ show i

-- Only lookups that can start at the image's own table (-1) observe it:
-- the prelude's _modResolve/_modHas (FPRLive resolve probes), Mod.fn, and
-- a row reader called from anywhere except the prelude helpers that
-- read attached plugin tables only (_modFindAt, _modFind, _modCompatAt and
-- their row walkers).
findImageTableReaders :: M.Map Name (S.Set Name) -> S.Set Name -> [Name]
findImageTableReaders nativeGraph nativeReach =
  filter (`S.member` nativeReach) ["_modResolve", "_modResolveFrom", "_modHas", "_modHasFrom", "Mod.fn"]
    ++ [ n
         | n <- S.toList nativeReach,
           S.notMember (liftedOwner n) attachedTableHelpers,
           any (`S.member` M.findWithDefault S.empty n nativeGraph) modRowReaders
       ]
  where
    -- a lambda lifted out of f is named $typed_lifted_<i>.<j>.f
    liftedOwner n = if "$typed_lifted_" `isPrefixOf` n then reverse (takeWhile (/= '.') (reverse n)) else n
    modRowReaders = [prefix ++ field | prefix <- ["Mod.", "BaseHost."],
                     field <- ["rows", "rowName", "rowHash", "rowIface", "rowFn", "rowArity"]]
    attachedTableHelpers = S.fromList ["_modMiss", "_modRow", "_modRowIn", "_modHit", "_modFindAt", "_modFind", "_modFindDown", "_modCompatAt", "_modCompatRows", "_modCompatRow", "_modCompatMatch", "_modResolveFrom", "_modHasFrom"]

-- Conservative source edges: every name spelled anywhere in a checked
-- (operator-resolved) unit definition that is itself a unit definition.
buildUnitReachEdges :: [(String, [STop])] -> ([STop] -> CheckedUnit) -> S.Set Name -> M.Map Name (S.Set Name)
buildUnitReachEdges units' owned allUnitDefs =
  M.unionWith S.union contractEdges . M.unionWith S.union fusionEdges $
    M.fromListWith
      S.union
      [ (n, topNames t `S.intersection` allUnitDefs)
        | (_, uts) <- units',
          not (null [() | TBind {} <- uts]),
          t@(TBind n _ _ _) <- checkedUnitTops (owned uts)
      ]
  where
    -- An exported function with a precondition is listed in the module
    -- table under its checked entry ($precondK.name), so keep those too.
    contractEdges = M.fromListWith S.union [(drop 1 (dropWhile (/= '.') m), S.singleton m) | m <- S.toList allUnitDefs, "$precond" `isPrefixOf` m, '.' `elem` m]
    -- List fusion (Core.Typed.ListFusion) rewrites a fold/map/filter/range
    -- pipeline into a call to a sibling worker of the same module, named
    -- by base name and the combinator's module hash (foldRange@h,
    -- mapRange@h, ...), which no source mentions. Keeping one combinator of
    -- a module keeps that module's whole worker family.
    fusionFamily = S.fromList ["map", "filter", "fold", "sum", "product", "length", "range", "_mapFilter", "_filterMapped", "mapRange", "_mapRangeForward", "_buildRange", "foldRange", "_lengthRange", "takeWhile", "foldTakeWhile", "lengthTakeWhile", "mapTakeWhile", "takeWhileMapped", "concatMap", "zipWith", "zip", "foldZipWith", "lengthZipWith"]
    baseOf n = takeWhile (/= '@') n
    hashOf n = drop 1 (dropWhile (/= '@') n)
    familyOf = M.fromListWith S.union [(hashOf n, S.singleton n) | n <- S.toList allUnitDefs, S.member (baseOf n) fusionFamily, '@' `elem` n]
    fusionEdges = M.fromList [(n, M.findWithDefault S.empty (hashOf n) familyOf) | n <- S.toList allUnitDefs, S.member (baseOf n) fusionFamily, '@' `elem` n]

buildHalArities :: Bool -> [STop] -> [(String, [STop])] -> [STop] -> M.Map Name Int
buildHalArities isBase preludeE' units' root' =
  M.unions
    [ M.fromList [(n, length as) | TSig n (as, _) _ <- preludeE' ++ concatMap snd units' ++ root'],
      M.map (\(Forall _ _ t) -> arrows t) builtinEnv,
      M.fromList
        ( [("$callActive", 1) | isBase]
            ++ VectorRead.peekArities
            ++ [ ("$receiveLoop", 2), ("$regionSeq", 1), ("$regionOpen", 1), ("$regionMark", 1),
                 ("$regionRoom", 1), ("$receiveReady", 2), ("$regionCycle", 2), ("$loopLeave", 2),
                 ("$callPend", 1), ("$callLeave", 2), ("$fnIs", 2) ]
        )
    ]
  where
    arrows (TFn _ r) = 1 + arrows r
    arrows _ = 0 :: Int

dumpCoreIfRequested :: Options.DiagnosticOptions -> Prog -> IO Prog
dumpCoreIfRequested diagnostic prog = do
  forM_ (Options.diagCore diagnostic) $ \want ->
    forM_ (M.toList prog) $ \(n, d) -> when (takeWhile (/= '@') n == want) $
      hPutStrLn stderr ("core " ++ n ++ ": " ++ show d)
  pure prog

writeApplyReport :: Options.DiagnosticOptions -> CompileArguments -> String -> String -> IO ()
writeApplyReport diagnostic opts label asm =
  when (Options.diagApply diagnostic || isJust (oCallables opts)) $
    hPutStrLn
      stderr
      ( "apply "
          ++ label
          ++ ": dispatch="
          ++ show (length [() | l <- lines asm, "fpr_apply" `List.isInfixOf` l, any (`List.isInfixOf` l) ["call ", "bl "]])
          ++ " known-partial="
          ++ show (length [() | l <- lines asm, "# pap-create:" `List.isPrefixOf` l])
          ++ " static-descriptors="
          ++ show (length [() | l <- lines asm, "# static-pap:" `List.isPrefixOf` l])
      )

prepareImageExports ::
  CompileArguments ->
  String ->
  String ->
  String ->
  [STop] ->
  [STop] ->
  PreTable ->
  [(Name, Type)] ->
  (Name -> Name) ->
  S.Set Name ->
  S.Set Name ->
  M.Map Name Int ->
  M.Map Name Int ->
  [ModExport] ->
  S.Set Name ->
  [STop] ->
  IO [ModExport]
prepareImageExports opts preludeHash rootHash tname foreignTops tops preTab interfaces interfaceName rootNames rootOwners definitionArities extFor exports prunedNames root' = do
  let rootExports =
        [ ModExport rootHash n n arity ""
          | oPlugin opts,
            TBind n _ _ _ <- root',
            S.member n rootOwners,
            Just arity <- [M.lookup n definitionArities]
        ]
      rawExports = [e {meArity = M.findWithDefault (meArity e) (meQual e) extFor} | e <- exports, S.notMember (meQual e) prunedNames] ++ rootExports
      checkedTypes = M.fromList interfaces
      contractTops = stripPosTops tops
      contractFor n = [(as, r, pres) | TSig q (as, r) pres <- contractTops, q == n]
      unsafeMarkers = [q | TSig q _ pres <- contractTops, any (\p -> (fst <$> p) == Just "$unsafe") pres]
      ownsUnsafe n marker
        | marker == "$module" = n `S.member` rootNames
        | "$module@" `isPrefixOf` marker = drop (length "$module") marker `List.isInfixOf` n
        | ".$module" `List.isSuffixOf` marker = take (length marker - length "$module") marker `isPrefixOf` n
        | otherwise = marker == n
      opaque n =
        any (ownsUnsafe n) unsafeMarkers
          || any (\(_, _, pres) -> any (\p -> (fst <$> p) == Just "$size") pres) (contractFor n)
      stamp e = case M.lookup (meQual e) checkedTypes of
        Nothing -> ""
        Just ty
          | opaque (meQual e) || oManifest opts /= Nothing -> ""
          | otherwise ->
              "fpr-interface-1/g"
                ++ show codegenRev
                ++ "/"
                ++ preludeHash
                ++ "/"
                ++ hashAST foreignTops
                ++ "/"
                ++ tname
                ++ "/hardfloat="
                ++ show (oHardFloat opts)
                ++ "/"
                ++ canonicalTypeWith interfaceName ty
                ++ "/precond=2"
                ++ "/contracts="
                ++ show (contractFor (meQual e))
                ++ "/arity="
                ++ show (meArity e)
      checkedTarget n = if M.member n preTab then checkedName n 0 else n
      imageExports = [e {meInterface = stamp e, meQual = checkedTarget (meQual e)} | e <- rawExports]
      sourceArities = arities tops
      badContractExports =
        [ meName e
          | e <- rawExports,
            M.member (meQual e) preTab,
            Just ps <- [M.lookup (meQual e) preTab],
            Just a <- [M.lookup (meQual e) sourceArities],
            a /= length ps
        ]
  unless (null badContractExports) $ do
    hPutStrLn stderr ("precondition: dynamic exports require matching signature and implementation arity: " ++ unwords badContractExports)
    exitFailure
  pure imageExports

admitBudgetsAndWrite ::
  CompileArguments ->
  Options.DiagnosticOptions ->
  FilePath ->
  String ->
  Maybe Integer ->
  Maybe Integer ->
  [Exports.PreparedExport] ->
  [LoweredAdapter] ->
  [CodeSymbol] ->
  Stack.Evidence ->
  Emission ->
  String ->
  IO () ->
  IO ()
admitBudgetsAndWrite opts diagnostic out targetName stackBudget heapBudget checkedExports adapters publicEntries stackProof rootEmission rootAsm reportRoot = do
  let timed = phaseTime (Options.diagTimings diagnostic)
  admitted <- case stackBudget of
    Nothing -> pure []
    Just limit ->
      either (\why -> hPutStrLn stderr ("error: " ++ why) >> exitFailure) pure
        (Stack.admitEvidence limit publicEntries stackProof)
  heapAdmitted <- case heapBudget of
    Nothing -> pure []
    Just limit ->
      either (\why -> hPutStrLn stderr ("error: " ++ why) >> exitFailure) pure
        ( Heap.admit
            limit
            publicEntries
            (emHeapEquations rootEmission ++ map loweredHeap adapters)
        )
  reportRoot
  let admissionNotes =
        [ "# native-stack-budget-v1: " ++ codeName entry ++ " peak=" ++ show bytes ++ " limit=" ++ show limit ++ " scope=c-entry-closed-unit"
          | Just limit <- [stackBudget],
            (entry, bytes) <- admitted
        ]
          ++ [ "# native-heap-budget-v1: " ++ codeName entry ++ " requests=" ++ show (Heap.requests d)
                 ++ " requested=" ++ show (Heap.requestedBytes d)
                 ++ " arena=" ++ show bytes
                 ++ " limit=" ++ show limit
                 ++ " scope=fresh-aligned-builtin-rv64-c-heap"
               | Just limit <- [heapBudget],
                 (entry, d, bytes) <- heapAdmitted
             ]
      admittedAsm = if null admissionNotes then rootAsm else rootAsm ++ unlines admissionNotes
  case heapBudget of
    Nothing -> timed "emit-root" (writeFile out admittedAsm)
    Just limit -> do
      let plans = M.fromList
            [(public, plan) | entry <- checkedExports,
             let plan = Adapter.adapterPlan (Exports.exportAdapter entry),
             let Adapter.CExportSymbol public = Adapter.adapterPublic plan]
          exportRow (symbol, demand, bytes) = do
            let public = codeName symbol
            plan <- maybe (fail ("missing checked C adapter for " ++ public)) pure (M.lookup public plans)
            let signature = Adapter.adapterSignature plan
            pure (public, JSON.object
              [("parameters", JSON.array (map (JSON.string . show) (Adapter.signatureParams signature))),
               ("result", JSON.string (show (Adapter.signatureResult signature))),
               ("requests", show (Heap.requests demand)),
               ("requested_bytes", show (Heap.requestedBytes demand)),
               ("required_arena_bytes", show bytes)])
      rows <- mapM exportRow heapAdmitted
      let assemblyBytes = TE.encodeUtf8 (T.pack admittedAsm)
      assemblyHash <- SHA256.bytesHex assemblyBytes
      timed "emit-root" (BS.writeFile out assemblyBytes)
      writeWhole (out ++ ".heap.json") (JSON.object
        [("schema", JSON.string "builtin-rv64-heap-admission-v1"),
         ("target", JSON.string targetName),
         ("abi", JSON.string (if oHardFloat opts then "lp64d" else "lp64")),
         ("assembly_sha256", JSON.string assemblyHash), ("codegen_revision", show codegenRev), ("limit", show limit),
         ("exports", JSON.object rows)] ++ "\n")
  mapM_ (putStrLn . drop 2) admissionNotes

writeDepfile :: FilePath -> M.Map FilePath String -> Maybe FilePath -> FilePath -> IO ()
writeDepfile out sources manifestPath depfile = do
  paths <- mapM makeAbsolute (M.keys sources ++ maybe [] pure manifestPath)
  target <- makeAbsolute out
  let escape '$' = "$$"
      escape c | c `elem` " #:\\\t" = ['\\', c]
               | otherwise = [c]
      quote = concatMap escape
  writeFile depfile (quote target ++ ": " ++ unwords (map quote paths) ++ "\n")

logEmissionSummary ::
  FilePath ->
  [(FilePath, String)] ->
  [(FilePath, String)] ->
  Bool ->
  Bool ->
  [Name] ->
  S.Set Name ->
  S.Set Name ->
  Prog ->
  [ModExport] ->
  M.Map Name Int ->
  IO ()
logEmissionSummary out preludeOut unitOuts pruneEligible reflective imageTableReaders allUnitDefs usedUnitNames rootProg imageExports extFor = do
  forM_ (preludeOut ++ unitOuts) $ \(p, note) -> putStrLn ("unit " ++ p ++ " (" ++ note ++ ")")
  when pruneEligible $
    putStrLn
      ( "used definitions: "
          ++ ( if reflective
                 then "the image's module table is read by name (" ++ unwords (take 4 imageTableReaders) ++ "), so all " ++ show (S.size allUnitDefs)
                 else show (S.size usedUnitNames) ++ " of " ++ show (S.size allUnitDefs)
             )
          ++ " imported unit definitions emitted"
      )
  putStrLn ("wrote " ++ out ++ " (" ++ show (M.size rootProg) ++ " supercombinators, linearity OK)")
  when (not (null imageExports)) $
    putStrLn ("module table: " ++ show (length [e | e <- imageExports, meArity e >= 1]) ++ " remote-callable exports")
  putStrLn "assumed external symbols (the fpr_g_ HAL/runtime contract):"
  putStrLn ("  " ++ unwords (externals extFor rootProg))

-- Every name spelled in a definition (variables, operators, constructors,
-- fields, binders). A superset of its global references, which is all the
-- used-definition reachability needs: extra names only keep extra code.
topNames :: STop -> S.Set Name
topNames t = case t of
  TBind n ps gs b -> S.fromList (n : concatMap patN ps ++ concatMap guardN gs ++ exprN b)
  _ -> S.empty
  where
    exprN e = case e of
      SVar n -> [n]
      SMark _ x -> exprN x
      SInt _ -> []
      SStrI segs -> concat [exprN x | SegExpr x <- segs]
      SApp a b -> exprN a ++ exprN b
      SLam ns b -> ns ++ exprN b
      SBlock ss b -> concatMap stmtN ss ++ exprN b
      SCase x alts -> exprN x ++ concat [patN p ++ exprN a | (p, a) <- alts]
      SBin op a b -> op : exprN a ++ exprN b
      SUnary op a -> op : exprN a
      SProj x ns -> exprN x ++ ns
      SRec fs -> concat [f : exprN x | (f, x) <- fs]
      SUpd x us -> exprN x ++ concat [fs ++ exprN y | (fs, y) <- us]
      STup xs -> concatMap exprN xs
      SList xs -> concatMap exprN xs
      SDelay x -> exprN x
      SForce x -> exprN x
      _ -> []
    stmtN st = case st of
      SBind n ns x -> n : ns ++ exprN x
      SBindPat p x -> patN p ++ exprN x
      SUnit x -> exprN x
    guardN g = case g of
      GBool x -> exprN x
      GPat p x -> patN p ++ exprN x
    patN p = case p of
      PVar n -> [n]
      PWild -> []
      PInt _ -> []
      PStr _ -> []
      PCon n qs -> n : concatMap patN qs
      PTup qs -> concatMap patN qs
      PRec ns -> ns
      PSig a b -> [a, b]
