-- One typed interpretation of native compiler switches. Drivers snapshot the
-- environment once; lowering and both caches consume that same interpretation.
-- Compatibility spellings remain at this boundary, not in backend passes.
module Compiler.Options
  (CompilerOptions(..), CodegenOptions(..), NativeOptions(..), DiagnosticOptions(..), DriverOptions(..),
   OptionError(..), parseCompilerOptions, readCompilerOptions,
   renderOptionError, codegenOptionFlags,
   codegenCacheIdentity, disableInlining) where
import Data.Bits (xor)
import Data.Word (Word64)
import Numeric (showHex)
import Compiler.Switch (switchValue,switchError)
import System.Environment (getEnvironment)
import System.Exit (exitFailure)
import System.IO (hPutStrLn,stderr)

data NativeOptions = NativeOptions
  { nativeSelfLoops :: Bool, nativeForwardParams :: Bool, nativeShallowStack :: Bool,
    nativeEntryArgs :: Bool, nativeSplitEntry :: Bool, nativeShrinkWrap :: Bool,
    nativeFpPool :: Bool, nativeLinkPairs :: Bool,
    -- C9 stage 1 on hosted x86-64 (docs/perf/2026-11-17-REGALLOC-DESIGN.md):
    -- entry arguments, the entry split, shrink-wrapped saves, the short
    -- epilogue and live-set saves around deep-equality slow paths; on
    -- unless FPR_NO_X64_RA=1. C9 stage 2 on the same frames: a spilled
    -- side of a register move is the frame access itself, values cross a
    -- cold live-set slow path in its argument registers (saved around it),
    -- move hints, and the fuel tick keeps rax; on unless FPR_NO_X64_SPLIT=1
    nativeX64Ra :: Bool, nativeX64Split :: Bool,
    -- C9: hosted x86-64 skips the entry stack check in a small leaf C cannot
    -- enter (Codegen.Target.Common.shallowEntry); on unless FPR_NO_SHALLOW_STACK=1
    nativeShallowDefault :: Bool } deriving (Eq,Show)
data CodegenOptions = CodegenOptions
  { nativeOptions :: NativeOptions, cgIndexedMemory :: Bool, cgFloatInline :: Bool,
    cgSimd :: Bool, cgFusion :: Bool, cgListFuse :: Bool, cgCaseKnown :: Bool, cgTypeSpec :: Bool, cgTypedCase :: Bool, cgVecPeek :: Bool, cgVectorFast :: Bool, cgStringFast :: Bool, cgInterval :: Bool, cgLoopMotion :: Bool, cgEarlyLoops :: Bool, cgFramelessEntry :: Bool, cgStringScan :: Bool,
    cgTrmc :: Bool, cgTickBatch :: Bool, cgTickWeight :: Bool, cgPairReturns :: Bool, cgFieldWorkers :: Bool, cgLocalProducts :: Bool, cgMapLookups :: Bool, cgPipelineInline :: Bool,
    cgReuse :: Bool, cgSpecialize :: Bool, cgKnownCalls :: Bool, cgReceiveTurns :: Bool, cgQosNativeOpt :: Bool, cgQosMotion :: Bool, cgBumpAlloc :: Bool, cgCompactCells :: Bool,
    cgPersistentLoop :: Maybe String, cgLoopRegions :: Bool, cgCallRegions :: Bool, cgInline :: Bool, cgOwnedMapFold :: Bool,
    -- keyed-list folds, shared-suffix maps, snoc folds (Frontend/KeyedListFold.hs,
    -- Frontend/ListRewrites.hs); on unless FPR_NO_KEYED_LIST_FOLD / FPR_NO_SNOC_FOLD=1;
    -- shared maps only with FPR_SHARED_MAP=1 (slower than List.map's own lowering on
    -- an owned list; docs/2026-11-18-KEYED-LIST-FOLDS.md)
    cgKeyedListFold :: Bool, cgSharedMap :: Bool, cgSnocFold :: Bool,
    -- proved predicates as facts for the range pass (docs/2026-12-01-ASSUME-FACTS.md):
    -- on unless FPR_NO_ASSUME=1; FPR_ASSUME_CHECK=1 keeps each one as a trap
    cgAssume :: Bool, cgAssumeCheck :: Bool } deriving (Eq,Show)
data DiagnosticOptions = DiagnosticOptions
  { diagTypedIr :: Maybe String, diagReceiveNotes :: Bool, diagApply :: Bool,
    diagPreconditions :: Bool, diagOpenIndexes :: Bool, diagUnsafeSuggest :: Bool,
    diagCore :: Maybe String, diagNativeInsns :: Bool, diagTimings :: Bool } deriving (Eq,Show)
data DriverOptions = DriverOptions
  { driverCC :: Maybe String, driverCostProbe :: Bool, driverNoRunCache :: Bool,
    -- the layout-check build of the runtime (C1 piece 2a, slice 1): compare the
    -- (tid, variant) layout table against the allocator's field count
    driverLayoutCheck :: Bool, driverLayoutFault :: Bool, driverLayoutReport :: Bool,
    -- the bump-check build of the runtime: verify the inline bump window
    -- against the current pool at every fuel tick and refill (2026-11-03)
    driverBumpCheck :: Bool, driverRegionProfile :: Bool, driverCompactCells :: Bool,
    driverForeign :: [FilePath] } deriving (Eq,Show)
data CompilerOptions = CompilerOptions
  { codegenOptions :: CodegenOptions, diagnosticOptions :: DiagnosticOptions,
    driverOptions :: DriverOptions } deriving (Eq,Show)
data OptionError = RetiredBackend | UnknownBackend String | BadSwitch String String deriving (Eq,Show)

parseCompilerOptions :: (String -> Maybe String) -> Either OptionError CompilerOptions
parseCompilerOptions env = do
  case env "FPR_TYPED_IR_BACKEND" of
    Nothing -> Right ()
    Just s | s `elem` ["","mixed","1"] -> Right ()
    Just s | s `elem` ["legacy","0","off"]->Left RetiredBackend
    Just s->Left (UnknownBackend s)
  -- Every switch is read here, so a value that is not on or off is refused
  -- before any setting is used (Compiler.Switch).
  oFprTypedIrSelfLoops <- switch True "FPR_TYPED_IR_SELF_LOOPS"
  yFprTypedIrForwardParams <- switch False "FPR_TYPED_IR_FORWARD_PARAMS"
  yFprTypedIrShallowStack <- switch False "FPR_TYPED_IR_SHALLOW_STACK"
  yFprTypedIrEntryArgs <- switch False "FPR_TYPED_IR_ENTRY_ARGS"
  yFprTypedIrSplitEntry <- switch False "FPR_TYPED_IR_SPLIT_ENTRY"
  yFprTypedIrShrinkWrap <- switch False "FPR_TYPED_IR_SHRINK_WRAP"
  oFprTypedIrFpPool <- switch True "FPR_TYPED_IR_FP_POOL"
  oFprTypedIrLinkPairs <- switch True "FPR_TYPED_IR_LINK_PAIRS"
  eFprNoX64Ra <- not <$> switch False "FPR_NO_X64_RA"
  eFprNoX64Split <- not <$> switch False "FPR_NO_X64_SPLIT"
  eFprNoShallowStack <- not <$> switch False "FPR_NO_SHALLOW_STACK"
  eFprNoIndexedMemory <- not <$> switch False "FPR_NO_INDEXED_MEMORY"
  eFprNoF64Inline <- not <$> switch False "FPR_NO_F64_INLINE"
  eFprNoVecSimd <- not <$> switch False "FPR_NO_VEC_SIMD"
  eFprNoVecFuse <- not <$> switch False "FPR_NO_VEC_FUSE"
  eFprNoListFuse <- not <$> switch False "FPR_NO_LIST_FUSE"
  eFprNoCaseKnown <- not <$> switch False "FPR_NO_CASE_KNOWN"
  eFprNoTypeSpec <- not <$> switch False "FPR_NO_TYPE_SPEC"
  eFprNoTypedCase <- not <$> switch False "FPR_NO_TYPED_CASE"
  eFprNoVecPeek <- not <$> switch False "FPR_NO_VEC_PEEK"
  eFprNoVecFast <- not <$> switch False "FPR_NO_VEC_FAST"
  eFprNoStrFast <- not <$> switch False "FPR_NO_STR_FAST"
  eFprNoInterval <- not <$> switch False "FPR_NO_INTERVAL"
  yFprTypedIrLoopMotion <- switch False "FPR_TYPED_IR_LOOP_MOTION"
  oFprTypedIrStringScan <- switch True "FPR_TYPED_IR_STRING_SCAN"
  oFprTypedIrEarlyLoops <- switch True "FPR_TYPED_IR_EARLY_LOOPS"
  yFprTypedIrFramelessEntry <- switch False "FPR_TYPED_IR_FRAMELESS_ENTRY"
  eFprNoTrmc <- not <$> switch False "FPR_NO_TRMC"
  eFprNoTickBatch <- not <$> switch False "FPR_NO_TICK_BATCH"
  eFprNoTickWeight <- not <$> switch False "FPR_NO_TICK_WEIGHT"
  eFprNoPairReturns <- not <$> switch False "FPR_NO_PAIR_RETURNS"
  eFprNoFieldWorkers <- not <$> switch False "FPR_NO_FIELD_WORKERS"
  eFprNoLocalProducts <- not <$> switch False "FPR_NO_LOCAL_PRODUCTS"
  eFprNoMapLookups <- not <$> switch False "FPR_NO_MAP_LOOKUPS"
  eFprNoPipelineInline <- not <$> switch False "FPR_NO_PIPELINE_INLINE"
  eFprNoReuse <- not <$> switch False "FPR_NO_REUSE"
  eFprNoSpec <- not <$> switch False "FPR_NO_SPEC"
  eFprNoKnownCalls <- not <$> switch False "FPR_NO_KNOWN_CALLS"
  eFprNoReceiveTurns <- not <$> switch False "FPR_NO_RECEIVE_TURNS"
  yFprQosNativeOpt <- switch False "FPR_QOS_NATIVE_OPT"
  eFprNoQosLoopMotion <- not <$> switch False "FPR_NO_QOS_LOOP_MOTION"
  eFprNoBumpAlloc <- not <$> switch False "FPR_NO_BUMP_ALLOC"
  oFprCompactCells <- switch True "FPR_COMPACT_CELLS"
  eFprNoLoopRegions <- not <$> switch False "FPR_NO_LOOP_REGIONS"
  eFprNoPersistentCopyOut <- not <$> switch False "FPR_NO_PERSISTENT_COPY_OUT"
  eFprNoCallRegions <- not <$> switch False "FPR_NO_CALL_REGIONS"
  eFprNoInline <- not <$> switch False "FPR_NO_INLINE"
  eFprNoOwnedMapFold <- not <$> switch False "FPR_NO_OWNED_MAP_FOLD"
  eFprNoKeyedListFold <- not <$> switch False "FPR_NO_KEYED_LIST_FOLD"
  yFprSharedMap <- switch False "FPR_SHARED_MAP"
  eFprNoSnocFold <- not <$> switch False "FPR_NO_SNOC_FOLD"
  eFprNoAssume <- not <$> switch False "FPR_NO_ASSUME"
  yFprAssumeCheck <- switch False "FPR_ASSUME_CHECK"
  yFprReceiveNotes <- switch False "FPR_RECEIVE_NOTES"
  yFprcApply <- switch False "FPRC_APPLY"
  yFprPrecondNotes <- switch False "FPR_PRECOND_NOTES"
  yFprOpenIndexes <- switch False "FPR_OPEN_INDEXES"
  yFprUnsafeSuggest <- switch False "FPR_UNSAFE_SUGGEST"
  yFprcNativeInsns <- switch False "FPRC_NATIVE_INSNS"
  yFprTimings <- switch False "FPR_TIMINGS"
  yFprCostProbe <- switch False "FPR_COST_PROBE"
  yFprLayoutCheck <- switch False "FPR_LAYOUT_CHECK"
  yFprLayoutFault <- switch False "FPR_LAYOUT_FAULT"
  yFprLayoutReport <- switch False "FPR_LAYOUT_REPORT"
  yFprBumpCheck <- switch False "FPR_BUMP_CHECK"
  yFprRegionProfile <- switch False "FPR_REGION_PROFILE"
  yFprNoRunCache <- switch False "FPR_NO_RUN_CACHE"
  let native=NativeOptions
        { nativeSelfLoops=oFprTypedIrSelfLoops, nativeForwardParams=yFprTypedIrForwardParams,
          nativeShallowStack=yFprTypedIrShallowStack, nativeEntryArgs=yFprTypedIrEntryArgs,
          nativeSplitEntry=yFprTypedIrSplitEntry, nativeShrinkWrap=yFprTypedIrShrinkWrap,
          nativeFpPool=oFprTypedIrFpPool, nativeLinkPairs=oFprTypedIrLinkPairs,
          nativeX64Ra=eFprNoX64Ra, nativeX64Split=eFprNoX64Split,
          nativeShallowDefault=eFprNoShallowStack }
      codegen=CodegenOptions
        { nativeOptions=native, cgIndexedMemory=eFprNoIndexedMemory, cgFloatInline=eFprNoF64Inline,
          cgSimd=eFprNoVecSimd, cgFusion=eFprNoVecFuse, cgListFuse=eFprNoListFuse, cgCaseKnown=eFprNoCaseKnown, cgTypeSpec=eFprNoTypeSpec, cgTypedCase=eFprNoTypedCase, cgVecPeek=eFprNoVecPeek, cgVectorFast=eFprNoVecFast, cgStringFast=eFprNoStrFast, cgInterval=eFprNoInterval, cgLoopMotion=yFprTypedIrLoopMotion,
          cgStringScan=oFprTypedIrStringScan,
          cgEarlyLoops=oFprTypedIrEarlyLoops && nativeSelfLoops native,
          cgFramelessEntry=yFprTypedIrFramelessEntry,
          cgTrmc=eFprNoTrmc, cgTickBatch=eFprNoTickBatch, cgTickWeight=eFprNoTickWeight, cgPairReturns=eFprNoPairReturns, cgFieldWorkers=eFprNoFieldWorkers, cgLocalProducts=eFprNoLocalProducts, cgMapLookups=eFprNoMapLookups,
          cgPipelineInline=eFprNoPipelineInline, cgReuse=eFprNoReuse, cgSpecialize=eFprNoSpec, cgKnownCalls=eFprNoKnownCalls,
          cgReceiveTurns=eFprNoReceiveTurns, cgQosNativeOpt=yFprQosNativeOpt, cgQosMotion=eFprNoQosLoopMotion, cgBumpAlloc=eFprNoBumpAlloc, cgCompactCells=oFprCompactCells, cgLoopRegions=eFprNoLoopRegions,
          cgPersistentLoop=if eFprNoPersistentCopyOut then Just (maybe "*" id (env "FPR_PERSISTENT_LOOP")) else Nothing, cgCallRegions=eFprNoCallRegions, cgInline=eFprNoInline, cgOwnedMapFold=eFprNoOwnedMapFold,
          cgKeyedListFold=eFprNoKeyedListFold, cgSharedMap=yFprSharedMap, cgSnocFold=eFprNoSnocFold,
          cgAssume=eFprNoAssume, cgAssumeCheck=yFprAssumeCheck }
      diagnostic=DiagnosticOptions
        { diagTypedIr=env "FPR_TYPED_IR", diagReceiveNotes=yFprReceiveNotes,
          diagApply=yFprcApply, diagPreconditions=yFprPrecondNotes, diagOpenIndexes=yFprOpenIndexes,
          diagUnsafeSuggest=yFprUnsafeSuggest, diagCore=env "FPR_DUMP_CORE",
          diagNativeInsns=yFprcNativeInsns, diagTimings=yFprTimings }
      driver=DriverOptions
        { driverCC=env "FPR_CC", driverCostProbe=yFprCostProbe,
          driverLayoutCheck=yFprLayoutCheck, driverLayoutFault=yFprLayoutFault,
          driverLayoutReport=yFprLayoutReport, driverBumpCheck=yFprBumpCheck,
          driverRegionProfile=yFprRegionProfile, driverCompactCells=oFprCompactCells,
          driverNoRunCache=yFprNoRunCache,
          driverForeign=maybe [] (filter (not . null) . split ':') (env "FPR_FOREIGN") }
  pure (CompilerOptions codegen diagnostic driver)
  where
    switch whenUnset name=either (\(n,v) -> Left (BadSwitch n v)) Right (switchValue whenUnset name (env name))

readCompilerOptions :: IO CompilerOptions
readCompilerOptions = do
  env<-getEnvironment
  either (\e -> hPutStrLn stderr (renderOptionError e) >> exitFailure) pure
    (parseCompilerOptions (`lookup` env))

renderOptionError :: OptionError -> String
renderOptionError RetiredBackend = "error: the legacy backend has been retired on every target; unset FPR_TYPED_IR_BACKEND or select mixed or 1"
renderOptionError (UnknownBackend value) = "FPR_TYPED_IR_BACKEND="++value++": expected mixed or 1"
renderOptionError (BadSwitch name value) = switchError name value

-- CLI and environment combine before either lowering or unit-cache identity.
disableInlining :: Bool -> CompilerOptions -> CompilerOptions
disableInlining disabled options = options {codegenOptions=cg {cgInline=cgInline cg && not disabled}}
  where cg=codegenOptions options

-- Unit and executable caches use the
-- same renderers, so a newly added unit-mode flag cannot be omitted there.
-- FP pooling is target-dependent; the run cache conservatively records it.
nativeOptionFlags :: Bool -> NativeOptions -> String
nativeOptionFlags fpAvailable n =
  "mixed"
  ++ flag (fpAvailable && nativeFpPool n) "-fpregs"
  ++ flag (not (nativeSelfLoops n)) "-noloops"
  ++ flag (nativeShallowStack n) "-shallow"
  ++ flag (nativeForwardParams n) "-forward"
  ++ flag (nativeEntryArgs n) "-entryargs"
  ++ flag (nativeSplitEntry n) "-split"
  ++ flag (nativeShrinkWrap n) "-wrap"
  ++ flag (not (nativeLinkPairs n)) "-nolinkpairs"
  ++ flag (not (nativeX64Ra n)) "-nox64ra"
  ++ flag (not (nativeX64Split n)) "-nox64split"
  ++ flag (not (nativeShallowDefault n)) "-noshallow"

optimizationFlags :: CodegenOptions -> String
optimizationFlags c = flag (cgQosNativeOpt c) "-qosnative1" ++ flag (not (cgQosMotion c)) "-noqosmotion" ++ (case cgPersistentLoop c of { Just "*" -> ""; Just n -> "-persist" ++ showHex (fnv n) ""; Nothing -> "-nopersist" }) ++ flag (not (cgCompactCells c)) "-c16" ++ flag (cgLoopMotion c) "-licm" ++ flag (not (cgEarlyLoops c)) "-noearlyloops" ++ flag (not (cgStringScan c)) "-nostrscan" ++ flag (cgFramelessEntry c) "-frameless" ++ concat
  [flag (not enabled) suffix | (enabled,suffix)<-
    [(cgPipelineInline c,"-nopinline"),(cgReuse c,"-noreuse"),
     (cgTrmc c,"-notrmc"),(cgTickBatch c,"-notickbatch"),(cgTickWeight c,"-notickweight"),(cgPairReturns c,"-nopairret"),(cgFieldWorkers c,"-nofields"),(cgLocalProducts c,"-nolocalproducts"),(cgMapLookups c,"-nomaplookups"),
     (cgOwnedMapFold c,"-noownedmapfold"),(cgKeyedListFold c,"-nokeyedlistfold"),
     (cgSnocFold c,"-nosnocfold"),(not (cgSharedMap c),"-sharedmap"),
     (cgTypeSpec c,"-notypespec"),(cgTypedCase c,"-notypedcase"),(cgBumpAlloc c,"-nobump"),(cgIndexedMemory c,"-noidx"),(cgReceiveTurns c,"-nort"),
     (cgLoopRegions c,"-nolr"),(cgCallRegions c,"-nocr"),
     (cgSpecialize c,"-nospec"),(cgKnownCalls c,"-noknowncalls"),(cgInline c,"-noinl"),
     (cgFloatInline c,"-nof64"),(cgVecPeek c,"-novp"),(cgVectorFast c,"-novecfast"),(cgStringFast c,"-nostrfast"),(cgInterval c,"-nointerval"),(cgAssume c,"-noassume")]] ++ flag (cgAssumeCheck c) "-assumecheck"
vectorOptionFlags :: CodegenOptions -> String
vectorOptionFlags c = flag (not (cgSimd c)) "-nosimd" ++ flag (not (cgFusion c)) "-nofuse" ++ flag (not (cgListFuse c)) "-nolistfuse" ++ flag (not (cgCaseKnown c)) "-nocaseknown"
-- Keep target and runtime ABI revisions outside the shared option key.
codegenOptionFlags :: Bool -> CodegenOptions -> String
codegenOptionFlags fpAvailable c =
  nativeOptionFlags fpAvailable (nativeOptions c) ++ optimizationFlags c ++ vectorOptionFlags c

codegenCacheIdentity :: CodegenOptions -> String
codegenCacheIdentity c = "compiler-options-v2:" ++ codegenOptionFlags True c

flag :: Bool -> String -> String
flag enabled text = if enabled then text else ""
fnv :: String -> Word64
fnv = foldl (\h c -> (h `xor` fromIntegral (fromEnum c)) * 1099511628211) 14695981039346656037
split :: Char -> String -> [String]
split sep s=case break (==sep) s of (a,[])->[a]; (a,_:rest)->a:split sep rest
