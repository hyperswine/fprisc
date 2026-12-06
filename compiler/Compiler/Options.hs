-- One typed interpretation of native compiler switches. Drivers snapshot the
-- environment once; lowering and both caches consume that same interpretation.
-- Compatibility spellings remain at this boundary, not in backend passes.
module Compiler.Options
  (CompilerOptions(..), CodegenOptions(..), NativeOptions(..), DiagnosticOptions(..), DriverOptions(..),
   Granularity(..), Strict(..), OptionError(..), parseCompilerOptions, readCompilerOptions,
   renderOptionError, nativeOptionFlags, optimizationFlags, vectorOptionFlags,
   codegenCacheIdentity, disableInlining) where
import Data.Bits (xor)
import Data.List (intercalate)
import Data.Word (Word64)
import Numeric (showHex)
import System.Environment (getEnvironment)
import System.Exit (exitFailure)
import System.IO (hPutStrLn,stderr)

-- Diagnostic selection granularity; CLI emission always requires complete
-- native coverage. Refusals never select another generator.
data Granularity = WholeUnit | PerFunction deriving (Eq,Show)
data Strict = StrictOff | StrictAll | StrictNames [String] deriving (Eq,Show)
data NativeOptions = NativeOptions
  { nativeGranularity :: Granularity, nativeStrict :: Strict,
    nativeSelfLoops :: Bool, nativeForwardParams :: Bool, nativeShallowStack :: Bool,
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
    cgTrmc :: Bool, cgTickBatch :: Bool, cgTickWeight :: Bool, cgPairReturns :: Bool, cgFieldWorkers :: Bool, cgTypedReturns :: Bool, cgTypedReuse :: Bool, cgTypedLower :: Bool, cgLocalProducts :: Bool, cgMapLookups :: Bool, cgPipelineInline :: Bool,
    cgReuse :: Bool, cgSpecialize :: Bool, cgKnownCalls :: Bool, cgReceiveTurns :: Bool, cgBumpAlloc :: Bool, cgCompactCells :: Bool,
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
    diagPreconditions :: Bool, diagUnsafeSuggest :: Bool,
    diagCore :: Maybe String, diagNativeInsns :: Bool, diagTimings :: Bool,
    -- lower every typed-class function from its erased Core too and compare
    diagTypedCompare :: Bool } deriving (Eq,Show)
data DriverOptions = DriverOptions
  { driverCC :: Maybe String, driverCostProbe :: Bool, driverNoRunCache :: Bool,
    -- the layout-check build of the runtime (C1 piece 2a, slice 1): compare the
    -- (tid, variant) layout table against the allocator's field count
    driverLayoutCheck :: Bool, driverLayoutFault :: Bool, driverLayoutReport :: Bool,
    -- the bump-check build of the runtime: verify the inline bump window
    -- against the current pool at every fuel tick and refill (2026-11-03)
    driverBumpCheck :: Bool, driverCompactCells :: Bool,
    driverForeign :: [FilePath] } deriving (Eq,Show)
data CompilerOptions = CompilerOptions
  { codegenOptions :: CodegenOptions, diagnosticOptions :: DiagnosticOptions,
    driverOptions :: DriverOptions } deriving (Eq,Show)
data OptionError = RetiredBackend | UnknownBackend String deriving (Eq,Show)

parseCompilerOptions :: (String -> Maybe String) -> Either OptionError CompilerOptions
parseCompilerOptions env = do
  granularity<-case env "FPR_TYPED_IR_BACKEND" of
    Nothing->Right PerFunction
    Just s | s `elem` ["","mixed"]->Right PerFunction
    Just "1"->Right WholeUnit
    Just s | s `elem` ["legacy","0","off"]->Left RetiredBackend
    Just s->Left (UnknownBackend s)
  let strict=case env "FPR_TYPED_IR_STRICT" of
        Nothing->StrictOff; Just ""->StrictOff; Just "all"->StrictAll
        Just names->StrictNames (filter (not . null) (split ',' names))
      native=NativeOptions
        { nativeGranularity=granularity, nativeStrict=strict,
          nativeSelfLoops=on "FPR_TYPED_IR_SELF_LOOPS", nativeForwardParams=yes "FPR_TYPED_IR_FORWARD_PARAMS",
          nativeShallowStack=yes "FPR_TYPED_IR_SHALLOW_STACK", nativeEntryArgs=yes "FPR_TYPED_IR_ENTRY_ARGS",
          nativeSplitEntry=yes "FPR_TYPED_IR_SPLIT_ENTRY", nativeShrinkWrap=yes "FPR_TYPED_IR_SHRINK_WRAP",
          nativeFpPool=on "FPR_TYPED_IR_FP_POOL", nativeLinkPairs=on "FPR_TYPED_IR_LINK_PAIRS",
          nativeX64Ra=enabled "X64_RA", nativeX64Split=enabled "X64_SPLIT",
          nativeShallowDefault=enabled "SHALLOW_STACK" }
      codegen=CodegenOptions
        { nativeOptions=native, cgIndexedMemory=enabled "INDEXED_MEMORY", cgFloatInline=enabled "F64_INLINE",
          cgSimd=enabled "VEC_SIMD", cgFusion=enabled "VEC_FUSE", cgListFuse=enabled "LIST_FUSE", cgCaseKnown=enabled "CASE_KNOWN", cgTypeSpec=enabled "TYPE_SPEC", cgTypedCase=enabled "TYPED_CASE", cgVecPeek=enabled "VEC_PEEK", cgVectorFast=enabled "VEC_FAST", cgStringFast=enabled "STR_FAST", cgInterval=enabled "INTERVAL", cgLoopMotion=yes "FPR_TYPED_IR_LOOP_MOTION",
          cgStringScan=on "FPR_TYPED_IR_STRING_SCAN",
          cgEarlyLoops=on "FPR_TYPED_IR_EARLY_LOOPS" && nativeSelfLoops native,
          cgFramelessEntry=yes "FPR_TYPED_IR_FRAMELESS_ENTRY",
          cgTrmc=enabled "TRMC", cgTickBatch=enabled "TICK_BATCH", cgTickWeight=enabled "TICK_WEIGHT", cgPairReturns=enabled "PAIR_RETURNS", cgFieldWorkers=enabled "FIELD_WORKERS", cgTypedReturns=enabled "TYPED_RETURNS", cgTypedReuse=enabled "TYPED_REUSE", cgTypedLower=enabled "TYPED_LOWER", cgLocalProducts=enabled "LOCAL_PRODUCTS", cgMapLookups=enabled "MAP_LOOKUPS",
          cgPipelineInline=enabled "PIPELINE_INLINE", cgReuse=enabled "REUSE", cgSpecialize=enabled "SPEC", cgKnownCalls=enabled "KNOWN_CALLS",
          cgReceiveTurns=enabled "RECEIVE_TURNS", cgBumpAlloc=enabled "BUMP_ALLOC", cgCompactCells=env "FPR_COMPACT_CELLS" /= Just "0", cgLoopRegions=enabled "LOOP_REGIONS",
          cgPersistentLoop=if enabled "PERSISTENT_COPY_OUT" then Just (maybe "*" id (env "FPR_PERSISTENT_LOOP")) else Nothing, cgCallRegions=enabled "CALL_REGIONS", cgInline=enabled "INLINE", cgOwnedMapFold=enabled "OWNED_MAP_FOLD",
          cgKeyedListFold=enabled "KEYED_LIST_FOLD", cgSharedMap=yes "FPR_SHARED_MAP", cgSnocFold=enabled "SNOC_FOLD",
          cgAssume=enabled "ASSUME", cgAssumeCheck=yes "FPR_ASSUME_CHECK" }
      diagnostic=DiagnosticOptions
        { diagTypedIr=env "FPR_TYPED_IR", diagReceiveNotes=yes "FPR_RECEIVE_NOTES",
          diagApply=yes "FPRC_APPLY", diagPreconditions=yes "FPR_PRECOND_NOTES",
          diagUnsafeSuggest=yes "FPR_UNSAFE_SUGGEST", diagCore=env "FPR_DUMP_CORE",
          diagNativeInsns=yes "FPRC_NATIVE_INSNS", diagTimings=yes "FPR_TIMINGS",
          diagTypedCompare=yes "FPR_TYPED_LOWER_CHECK" }
      driver=DriverOptions
        { driverCC=env "FPR_CC", driverCostProbe=yes "FPR_COST_PROBE",
          driverLayoutCheck=yes "FPR_LAYOUT_CHECK", driverLayoutFault=yes "FPR_LAYOUT_FAULT",
          driverLayoutReport=yes "FPR_LAYOUT_REPORT", driverBumpCheck=yes "FPR_BUMP_CHECK", driverCompactCells=env "FPR_COMPACT_CELLS" /= Just "0",
          driverNoRunCache=maybe False (not . null) (env "FPR_NO_RUN_CACHE"),
          driverForeign=maybe [] (filter (not . null) . split ':') (env "FPR_FOREIGN") }
  pure (CompilerOptions codegen diagnostic driver)
  where
    yes n=env n==Just "1"
    on n=env n/=Just "0"
    enabled n=not (yes ("FPR_NO_"++n))

readCompilerOptions :: IO CompilerOptions
readCompilerOptions = do
  env<-getEnvironment
  either (\e -> hPutStrLn stderr (renderOptionError e) >> exitFailure) pure
    (parseCompilerOptions (`lookup` env))

renderOptionError :: OptionError -> String
renderOptionError RetiredBackend = "error: the legacy backend has been retired on every target; unset FPR_TYPED_IR_BACKEND or select mixed or 1"
renderOptionError (UnknownBackend value) = "FPR_TYPED_IR_BACKEND="++value++": expected mixed (per function, the default), 1 (whole units) "

-- CLI and environment combine before either lowering or unit-cache identity.
disableInlining :: Bool -> CompilerOptions -> CompilerOptions
disableInlining disabled options = options {codegenOptions=cg {cgInline=cgInline cg && not disabled}}
  where cg=codegenOptions options

-- Existing unit-key spelling is stable. Build's executable cache uses these
-- same renderers, so a newly added unit-mode flag cannot be omitted there.
-- FP pooling is target-dependent; the run cache conservatively records it.
nativeOptionFlags :: Bool -> NativeOptions -> String
nativeOptionFlags fpAvailable n =
  (if nativeGranularity n==PerFunction then "mixed" else "")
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
  ++ case nativeStrict n of
    StrictOff->""; StrictAll->"-strictall"
    StrictNames names->"-strict"++take 12 (showHex (fnv (intercalate "," names)) "")

optimizationFlags :: CodegenOptions -> String
optimizationFlags c = (case cgPersistentLoop c of { Just "*" -> ""; Just n -> "-persist" ++ showHex (fnv n) ""; Nothing -> "-nopersist" }) ++ flag (not (cgCompactCells c)) "-c16" ++ flag (cgLoopMotion c) "-licm" ++ flag (not (cgEarlyLoops c)) "-noearlyloops" ++ flag (not (cgStringScan c)) "-nostrscan" ++ flag (cgFramelessEntry c) "-frameless" ++ concat
  [flag (not enabled) suffix | (enabled,suffix)<-
    [(cgPipelineInline c,"-nopinline"),(cgReuse c,"-noreuse"),
     (cgTrmc c,"-notrmc"),(cgTickBatch c,"-notickbatch"),(cgTickWeight c,"-notickweight"),(cgPairReturns c,"-nopairret"),(cgFieldWorkers c,"-nofields"),(cgTypedReturns c,"-notypedret"),(cgTypedReuse c,"-notypedreuse"),(cgTypedLower c,"-notypedlower"),(cgLocalProducts c,"-nolocalproducts"),(cgMapLookups c,"-nomaplookups"),
     (cgTypeSpec c,"-notypespec"),(cgTypedCase c,"-notypedcase"),(cgBumpAlloc c,"-nobump"),(cgIndexedMemory c,"-noidx"),(cgReceiveTurns c,"-nort"),
     (cgLoopRegions c,"-nolr"),(cgCallRegions c,"-nocr"),
     (cgSpecialize c,"-nospec"),(cgKnownCalls c,"-noknowncalls"),(cgInline c,"-noinl"),
     (cgFloatInline c,"-nof64"),(cgVecPeek c,"-novp"),(cgVectorFast c,"-novecfast"),(cgStringFast c,"-nostrfast"),(cgInterval c,"-nointerval"),(cgAssume c,"-noassume")]] ++ flag (cgAssumeCheck c) "-assumecheck"
vectorOptionFlags :: CodegenOptions -> String
vectorOptionFlags c = flag (not (cgSimd c)) "-nosimd" ++ flag (not (cgFusion c)) "-nofuse" ++ flag (not (cgListFuse c)) "-nolistfuse" ++ flag (not (cgCaseKnown c)) "-nocaseknown"
codegenCacheIdentity :: CodegenOptions -> String
codegenCacheIdentity c = "compiler-options-v1:" ++ nativeOptionFlags True (nativeOptions c)
  ++ optimizationFlags c ++ vectorOptionFlags c

flag :: Bool -> String -> String
flag enabled text = if enabled then text else ""
fnv :: String -> Word64
fnv = foldl (\h c -> (h `xor` fromIntegral (fromEnum c)) * 1099511628211) 14695981039346656037
split :: Char -> String -> [String]
split sep s=case break (==sep) s of (a,[])->[a]; (a,_:rest)->a:split sep rest
