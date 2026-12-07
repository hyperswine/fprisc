{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE TupleSections #-}

-- Core planning and typed native generation for RV32/RV64, AArch64 and x86-64.
-- All executable functions and column kernels pass through verified typed IR.
-- Static PAPs, constructor constants and module registries have a separate
-- native data owner. Refusals are diagnostics; no text translator is retained.

module Codegen (emitProgram, emitProgramWith,emitProgramWithSymbols,emitProgramWithImports,emitCheckedProgramWithImports,emitProductProgramWithImports, emitTypedProductProgramWithImports, emitWithStackAdapters, TypedUse (..), Emission (..), NativeMode (..), NativeBackend (..), Granularity (..), Strict (..), externals, Target (..), rv64, rv32, codegenRev, productBackendWidth, foreignEntries, normalizesLiterals, planRewrites) where
-- NOTE: emitProgram's `spec` flag gates Vec.map/filter/fold loop
-- specialization. All scalar backends support the shared saved-register
-- convention; x64 uses its XMM shadow bank for s6..s11.

import Modules (ModExport (..))
import Compiler.Options (Granularity(..), Strict(..))

import Control.Monad (when, unless)
import Control.Monad.Writer.Lazy (WriterT, runWriterT, tell)
import qualified Control.Monad.State.Lazy as Cache
import Control.Monad.State.Strict (evalStateT,get,put,lift)
import Data.List (elemIndex, intercalate, isPrefixOf, nub)
import qualified Codegen.Heap as Heap
import qualified Codegen.Target.A64 as A64
import qualified Data.Map.Lazy as ML
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Text.Read (readMaybe)
import Data.Maybe (fromMaybe, isJust)
import Codegen.IR (Program, Fn (..), Block (..), Instr (..), Op (OFunValue), Width (..), ArithOp (..), FloatOp (..), simdRegisters)
import qualified Codegen.NativeData as NativeData
import qualified Codegen.Kernel as K
import Codegen.Expression (lowerFn, lowerProgram, Prim (..))
import qualified Codegen.Simplify as Simplify
import Codegen.InlineCalls (InlinePolicy(..), inlineSummaries)
import Codegen.Summary (Summary, summarize, carry, summaryFn)
import Codegen.Split (splitEntrySummary, callLike, preservedOnX64)
import Codegen.Target.Common (Tune (..), noTune, mangleName,SymbolPolicy,publicSymbols,symbolNames,visibilityFor,Visibility(..))
import Codegen.Policy (Profile (..), StackPolicy(..), Policy (..), m2Policy, policyWidth)
import qualified Codegen.Target.X64 as X64
import qualified Codegen.Target.RV as RV
import Codegen.Target.A64 (A64Config (..), HartAccess, NativeFn (..), ObjectFormat (..), emitFnA64WithSummary)
import Codegen.Target.Common (rodataDirective, stringLabel, stringObjectWidth, boxedFloatObject, bigIntObject)
import Codegen.Bounds (Report (..))
import qualified Codegen.Stack as Stack
import Codegen.Verify (verifySummariesWidth, simdExprOk)
import Codegen.Dump (dumpFn)
import Codegen.Eval (Outcome (..), Failure (..), Event (..), RV (..), evalProgramWidth)
import Compiler.DataLayout (Kind(..))
import Workers (ScalarSignatures, scalarPrimitives)

import Core.Syntax (Core (..), Prog, freeVars)
import Core.Syntax (productMarker)
import Core.Syntax
import Core.Primitives (corePrims, primArities, entryTickName)
import Core.Opt.Normalize (normIn, indexedMemory)
import Core.Opt.Vector
import Core.Opt.Vector.Plan
import Codegen.LowerTyped (FunctionBuilder, Rewrites (..), visitKernels, lowerPrepared, prepareColumns)
import Core.LoweringPlan (TE)
import Core.Typed.VariantReturns (isVariantTwin)
import Core.Opt.ProductParameters

-- bump on ANY change to emitted code: it keys the build/units cache
-- (a unit's content hash names its SOURCE, not its compilation)
codegenRev :: Int
codegenRev = 299 -- shared expression emission; literal left shift evaluates its input once
-- 297: record-column callbacks use scoped native expression plans
-- 296: vector kernels use the shared native CFG call splice; 295: checked native bodies own vector kernel selection and parameter scope; 294: preserve adjacent entry fuel ticks on all native targets; 293: record kernels distinguish capture layouts and require matching shapes in compositions; 292: fuel batching preserves a charge on every reachable cycle; 291: vector kernel callbacks use the original selected CFG or their checked home builder; 290: owned lists made on typed Core (Core.Typed.OwnedLists, a link stage before regions): a loop that hands `List.map f ps` to its own next turn gets twins `$worker.spine.{loop.N,map,cursor}..` that write each cell over the cell read and a record or tuple element over the old one; a twin loop's region carries the mutating bit; no call region around a call of a twin; 289: trie walker twins on typed Core (Core.Typed.OwnedMaps.trieWalkerTwin): a std/hashmap walker's `nodeWith n i t c2` in a tail tuple becomes `nodeSet i t c2`, and a Tip or More built where the tree is one is written over it; std/hashmap is known by insGo and pair; an empty map may take several functions (`empty hash cmp`); the erased trie twins of Reuse.ListSpine no longer apply; 288: owned maps made on typed Core (Core.Typed.OwnedMaps, a link stage before regions): a std/map that starts empty and is threaded through a loop gets twins `$worker.mapown.{walk,op,loop,entry}..` that write tree nodes and the Map wrapper in place, lowered from typed plans; a twin loop's region carries the mutating bit and the written component (Core.Region.Syntax.mutationBits); no call region around a call of a twin; the erased std/map twins of Reuse.ListSpine no longer apply; 287: a list literal answered is a Cons product (Core.Typed.ProductReturns): a function whose every result is a list literal of one element or more gets a twin `$worker.ret2.NAME` that writes the literal as its first cell; a site keeps its arms but those of other constructors (`Nil`), which never run; the erased return twins of `stopSource` in std/browser go; 286: std/map lookups by a known comparator on typed Core (Core.Typed.MapLookups): a saturated getGo/getOrGo/memberGo call whose comparator is a local, with exactly one candidate of its type among the global comparators of the artifact's empty maps, becomes `if $fnIs c g then walker g .. else walker c ..`, and callback specialization clones the walker with g inlined; the erased Reuse lookup twins (lookupTwins, walkerPlans) go; 285: product-return sites in inlined clause functions (Core.Typed.ProductReturns.readable): a local bound to the call and read as one parameter of a clause match (`Match (FunctionMatch _)`) whose clauses take it apart at that parameter, or do not look at it, and that no other parameter reads, calls the twin, for products of two fields or more; the erased twins of `toast` sites in inventory and of `slice` in the wasm actors go; 284: one-field return twins made on typed Core (Core.Typed.ProductReturns): a function whose every result is one constructor or record of one field gets a twin `$worker.ret1.NAME` that answers the field as an ordinary value; a pattern binding, a `case` (arms of other constructors go) or a local read only by its field or cases calls the twin; the erased `ret1` twins go; 283: list literals taken apart after TRMC (Core.Typed.CaseKnown.caseKnownAfterTrmcClosed, in the TRMC stage, where TRMC built an append): the case of known constructor knows a list literal as a constructor, and a local bound to a constructor or list literal and read only as the scrutinee of cases gets a local per field that is not a local or a literal; the erased `$worker.ret2.Cons` twins of literals go; 282: product twins of code entries with captures (Core.Typed.ProductReturns): a walker into which callback specialization copied its callback (`$typed.mono...`) gets a return twin with the same captures, and a site hands the twin the captures it handed the entry; 281: local packs made on typed Core (Core.Typed.LocalProducts.localPacksClosed, the last link stage; the erased LocalPacks pass is gone): a let or pattern binding whose value is a cheap tree of tests ending in one tuple or record of two to eight fields, or in an update of a record planned over one layout, read only by field, keeps the tree and answers its fields in registers from the typed lowering; the copies take a tree after pattern bindings in front; the erased pool-reset analysis does not count a pack as a call (Reuse.Analysis.poolResetters); 280: product twins of join points (Core.Typed.ProductReturns): a result that comes through a join point answers in registers, the twin jumping to the join point's twin; a call fits an entry when a row variable stands for a record's extra fields (Type.Relation.instanceOf), for return twins, field workers and variant twins; the erased reuse pass leaves return twins alone (Reuse.hs); 279: product-return sites through `case` (Core.Typed.ProductReturns): a call whose answer a `case` takes apart, or a record read only by its fields, calls the twin; a call of a return twin is the function's own call for owned-map walkers (Reuse.ListSpine) and tick batching (Codegen.Placement); 278: variant returns made on typed Core (Core.Typed.VariantReturns, the last link stage; the erased Core.Opt.VariantReturns is gone): a twin and every function that calls one are emitted from the typed lowering; a site may follow entry ticks; 277: an update of a record written in place builds one record (Core.Typed.LocalProducts); 276: the erased scalar workers and local products are gone; tuples, records and constructors built only to be taken apart are taken apart on typed Core (Core.Typed.LocalProducts, before TRMC); typed product returns cover loops without a planned loop region; 275: consuming workers made on typed Core (Core.Typed.Reuse.Plan; a fresh local handed to a definition that rebuilds its parameter calls the definition's private worker); typed reuse of an update over an open row with one layout; cheap local products are left to the erased optimizer only when every use reads a field; 274: constructor reuse made on typed Core after product returns (Core.Typed.ReuseCell; a product built from the fields of a local that holds a cell of its own is written over it; cheap local products the erased optimizer scalarizes are left alone); 273: region placement planned in the link pipeline before product returns (call regions in the checked code, loop regions settled from the plan at emission); a call under a region is never a twin site; 272: product-return twins of non-loop functions made on typed Core (Core.Typed.ProductReturns), across the image; an imported twin answers in registers; 271: field workers made on typed Core (Core.Typed.FieldWorkers), across the image; the erased field-worker pass is gone; 270: known calls resolved before erasure (closures, partial applications, function names; the erased specializer and erased vector fusion are gone); 268: big-integer literals as static objects (OBigInt), right shift by a literal as one arithmetic shift (OSarImm), F64.toInt answers an Option; 267: exact shifts and literals of any size; 266: String lengths as facts (one value per String, dead length fragments dropped); 265: assumptions read as range facts; bounded exact Int operations on raw words (264: small literal + - * folded in the IR)
-- 253 merge of main's raw I64 locals (251) into the x64 closure fast path (252).
-- 220 Forward range/map fusion.
-- 219 -- QOS app images take the receive-loop form; slot-carried small messages (218: weighted ticks: a tick charges the worst-case instruction count of the code it covers 217: early IR loops and String-scan versioning (several strings) by default; raw loop-carried Ints (216: A64 compare-and-branch, one-word String guard))

-- Target planning and native selection. The value
-- representation is IDENTICAL on both targets modulo the word size W:
-- header u32 tid | u32 var at 0/4, fields at 8 + W*i, ints (n<<1)|1.
data Target = Target
  { tgtW :: Int,        -- bytes per word (8 / 4)
    tgtName :: String,  -- for the banner comment
    tgtFuel :: Bool,    -- cooperative scheduler instrumentation
    tgtArc :: Bool,     -- explicit field layouts for managed constructors
    tgtStackReport :: Bool, -- explicit report/admission or public C entries
    tgtHeapProof :: Bool, -- opt-in cumulative builtin ARC allocation analysis
    tgtWeak :: Bool,    -- a LIBRARY unit: its unqualified globals (the
                        -- constructor stubs, $arc.mainManaged) are emitted
                        -- .weak so a program unit's copies win at link
    tgtSimd :: Bool, -- A64 NEON/x64 SSE2, scalar fallback/tails remain available
    tgtFusion :: Bool, -- differential switch for pipeline passes
    tgtFloatInline :: Bool, -- F64 fast paths; false keeps the C primitives for differential checks
    tgtScalarFast :: Bool, -- normalize Core and enable private scalar workers
    tgtIndexedMemory :: Bool, -- fuse private manual Addr.add/access/release
    tgtPipelineInline :: Bool,
    tgtReuse :: Bool,
    tgtTypedIr :: Maybe String, -- optional lowering report; does not change emitted code
    tgtHal :: M.Map String Int, -- primitive name -> arity (builtin schemes and
                        -- foreign declarations): a saturated call to one is
                        -- a direct `call fpr_g_<name>_call<n>` (fpr.h FPR_FN)
    tgtPolicy :: Policy, -- the profile the typed-IR lowering states (Codegen.Policy)
    tgtNative :: Maybe NativeMode -- native target plan; CLI compilation always supplies one
  }

data NativeBackend = DirectA64 ObjectFormat HartAccess | DirectX64 ObjectFormat | DirectQX64 | DirectRV Width RV.RVHart deriving (Show)

data NativeMode = NativeMode
  { nmGranularity :: Granularity,
    nmStrict :: Strict,
    nmTargetName :: String,
    nmBackend :: Maybe NativeBackend, -- Nothing: no native implementation for this requested target
    nmForwardParams :: Bool, -- preserve forwarding arguments only on entry slow paths
    nmTune :: Tune, -- the fib experiments (docs/2026-10-22-TYPED-IR-FIB.md)
    nmSplitEntry :: Bool, -- Codegen.Split before selection
    nmSelfLoops :: Bool, -- self tail calls as loops rather than frame re-entry
    nmFramelessEntry :: Bool, -- step 1: entry checks before the frame (A64 first)
    nmX64Ra :: Bool -- C9 stage 1 on hosted x86-64 (FPR_NO_X64_RA=1 restores the earlier frames)
  }
  deriving (Show)

data Emission = Emission
  { emNotes :: [String],
    emNative :: [String], -- native instructions and their literal pools
    emNativeNames :: [String], -- the functions the native backend emitted
    emHeapEquations :: ![Heap.Equation], -- force disabled analysis to [] before retaining any IR

    emInstructionReports :: [(String, Report)],
    emStackEvidence :: Stack.Evidence,
    emScalarFallbacks :: [(String, String)], -- scalar selection refusals, before kernel diagnostics
    emRefusals :: [(String, String)], -- functions and kernels it did not emit natively, with reasons
    emData :: [String], -- static objects in the selected target syntax
    emTypedUse :: TypedUse
  }

-- What emission lowered each function from. `tuTyped`: its typed lowering;
-- `tuVariant`: likewise, a variant twin or a function that calls one
-- (Core.Typed.VariantReturns); `tuCore`: Core that is itself the plan (the
-- ARC profile's ownership Core), when no typed lowerings were handed over.
data TypedUse = TypedUse
  { tuTyped :: [String],
    tuVariant :: [String],
    tuCore :: [String],
    tuRefused :: [(String, String)] }

rv64, rv32 :: Target
rv64 = Target {tgtW=8,tgtName="rv64",tgtFuel=True,tgtArc=False,tgtWeak=False,tgtHeapProof=False,tgtStackReport=False,
  tgtSimd=False,tgtFusion=True,tgtFloatInline=True,tgtScalarFast=True,tgtIndexedMemory=True,
  tgtPipelineInline=True,tgtReuse=True,
  tgtTypedIr=Nothing,tgtHal=M.empty,tgtPolicy=m2Policy,
  tgtNative=Just (defaultMode (DirectRV (policyWidth m2Policy) RV.HartTp))}
rv32 = rv64 {tgtW=4,tgtName="rv32",tgtFloatInline=False,
  tgtPolicy=m2Policy {polProfile=Rv32},
  tgtNative=Just (defaultMode (DirectRV (policyWidth (m2Policy {polProfile=Rv32})) RV.HartTp))}

defaultMode :: NativeBackend -> NativeMode
defaultMode backend = NativeMode PerFunction StrictAll "native" (Just backend) False noTune False True False False

-- FPR_TYPED_IR: a report of the typed IR the emission lowered and
-- simplified (docs/2026-10-20-TYPED-NATIVE-IR-PLAN.md): which functions
-- lowered, why the others did not, their dumps (`dump`, `dumplowered`) and
-- the reference evaluator's answer for `eval:<fn>:<int>...`. These are the
-- functions the backend was given (Codegen.nativeSelect), not a second
-- lowering. Nothing here changes what is emitted.
data LoweredIR = LoweredIR
  { irFunctions :: Program, -- selected bodies before cross-function inlining
    irLowered :: M.Map String Summary, -- as lowered, calls inlined
    irSimplified :: M.Map String Summary, -- what the backend consumes
    irRemoved :: M.Map String Int, -- instructions simplification removed
    irFailures :: [(String, String)] }

typedIrNotes :: Maybe String -> Policy -> Int -> LoweredIR -> [String]
typedIrNotes Nothing _ _ _ = []
typedIrNotes (Just mode) policy emittedCount (LoweredIR _ input output removed failures) =
  case verifySummariesWidth (policyWidth policy) input >> verifySummariesWidth (policyWidth policy) output of
    Left err -> error ("typed-ir: " ++ err)
    Right () ->
      ["typed-ir: coverage " ++ show (M.size simplified) ++ "/" ++ show emittedCount ++ " functions"]
        ++ ["typed-ir: " ++ n ++ " lowered (" ++ show (length (fnBlocks f)) ++ " blocks, " ++ show (sum (map (length . bInstrs) (fnBlocks f))) ++ " instructions"
              ++ maybe "" (\k -> ", " ++ show k ++ " removed by simplification") (M.lookup n removed) ++ ")" | (n, f) <- M.toList simplified]
        ++ ["typed-ir: " ++ n ++ " fallback: " ++ r | (n, r) <- failures]
        ++ (if "dump" `elem` ws then concatMap (map ("typed-ir: | " ++) . lines . dumpFn) (M.elems simplified) else [])
        ++ (if "dumplowered" `elem` ws then concatMap (map ("typed-ir: lowered | " ++) . lines . dumpFn) (M.elems lowered) else [])
        ++ concatMap evalNote ws
  where
    lowered = M.map summaryFn input
    simplified = M.map summaryFn output
    -- the lowered program is the differential oracle of every evaluation
    ws = words mode
    evalNote w = case splitOn ':' w of
      ("eval" : fn : args) | Just ns <- mapM readMaybe args ->
        let out = evalProgramWidth (policyWidth policy) simplified fn (map RInt ns)
            out0 = evalProgramWidth (policyWidth policy) lowered fn (map RInt ns)
            shown = "typed-ir: eval " ++ fn ++ concatMap ((' ' :) . show) (ns :: [Integer])
            counts = " (" ++ show (length [() | EvSafepoint _ <- ocEvents out]) ++ " safepoints, " ++ show (length [() | EvCall _ _ <- ocEvents out]) ++ " calls)"
         in if out /= out0
              then error ("typed-ir: simplification changed the evaluation of " ++ shown ++ ":\n  lowered:    " ++ show out0 ++ "\n  simplified: " ++ show out)
              else [ case ocResult out of
                       Right (RInt n) -> shown ++ " = " ++ show n ++ counts
                       Right v -> shown ++ " = " ++ show v ++ counts
                       Left (Trap msg) -> shown ++ " trap: " ++ msg ++ counts
                       Left (Stuck msg) -> shown ++ " stuck: " ++ msg ++ counts ]
      _ -> []
    splitOn c s = case break (== c) s of
      (a, _ : rest) -> a : splitOn c rest
      (a, []) -> [a]

-- every CVar that is neither local, global, nor core prim: the assumed
-- external symbol set (for reporting the HAL contract)
externals :: M.Map String Int -> Prog -> [String]
externals ext prog = S.toList (S.fromList (concat [go (S.fromList ps) b [] | (_, (ps, b)) <- M.toList prog]))
  where
    -- `env` is a Set and the result an accumulator: a list env made every
    -- variable test cost the number of lets above it (a 16000-let body
    -- spent a quarter of its compile here)
    prims = S.fromList (corePrims ++ map fst scalarPrimitives)
    go env e acc = case e of
      CVar n
        | S.member n env || M.member n prog || M.member n ext || S.member n prims -> acc
        | "$sym." `isPrefixOf` n -> acc -- a linker symbol, not a runtime contract
        | n == entryTickName || n == "$trmc.setTail" || n == "$reuse.fresh" -> acc -- internal lowering forms
        | Just _ <- productMarker n -> acc
        | otherwise -> n : acc
      CApp a b -> go env a (go env b acc)
      CLet x a b -> go env a (go (S.insert x env) b acc)
      CIf a b c -> go env a (go env b (go env c acc))
      CMk _ _ fs -> foldr (go env) acc fs
      CTagEq _ _ x -> go env x acc
      CProj _ x -> go env x acc
      CLam ps b -> go (S.union (S.fromList ps) env) b acc
      _ -> acc

-- Runtime entries for saturated primitive calls and first-class primitive
-- values. Core primitives use fpr_prim_fn_/fpr_prim_obj_; foreign declarations
-- use fpr_g_ with the runtime's C ABI arity limit.
-- Where typed reuse writes cells and the runtime builds strings, and where
-- let normalization goes with it: the plan's two rewrites (planRewrites).
reuses :: Target -> Bool
reuses tgt = tgtReuse tgt && tgtW tgt == 8 && tgtFuel tgt && not (tgtArc tgt)

normalizesLiterals :: Target -> Bool
normalizesLiterals tgt = reuses tgt && tgtScalarFast tgt

-- the erased optimizer's rewrites the typed plan is given on this target
planRewrites :: Target -> Rewrites
planRewrites tgt = Rewrites {rewriteLets = normalizesLiterals tgt, rewriteStrings = reuses tgt}

foreignEntries :: Target -> M.Map String Prim
foreignEntries tgt =
  M.union
    (M.fromList [(n, Prim a (Just ("fpr_prim_fn_" ++ mangleName n)) (if n `elem` corePrims then Just ("fpr_prim_obj_" ++ mangleName n) else Nothing)) | (n, a) <- primArities])
    -- Inference introduces layout-aware vector entries and boxed I64
    -- operators after source
    -- declarations have been collected (Infer.applySites). They are not
    -- public source primitives, so tgtHal need not contain them. Preserve
    -- the existing runtime V ABI and any explicitly declared entry.
    (M.fromList [(n, Prim a (if a <= 6 then Just ("fpr_g_" ++ mangleName n ++ "_call" ++ show a) else Nothing) (Just ("fpr_g_" ++ mangleName n)))
                | (n, a) <- M.toList (M.union (tgtHal tgt) (M.fromList ([("Vec.fromListAs", 2), ("Vec.mapAs", 3)]
                     ++ [("I64." ++ op, 2) | op <- ["+", "-", "*", "/", "<", ">", "<=", ">=", "==", "!="]]
                     -- C6 stage 3c: an I64 constructor field's store and load
                     ++ [("I64.toField", 1), ("I64.ofField", 1)])))])

-- The native backend's selection over a unit's emitted functions: the
-- typed-IR lowering, the verifier (a failure is a compiler error), then
-- direct target selection per function.  A lowering refusal or a selection
-- refusal is a reported fallback; an invalid
-- selection, placement or layout is a compiler error.  Whole-unit
-- granularity turns one fallback into the unit's.
emitNative :: Target -> NativeMode -> SymbolPolicy -> NativeBackend -> Summary -> Either String NativeFn
emitNative tgt nm symbols backend = case backend of
  DirectA64 fmt hart -> emitFnA64WithSummary symbols (A64Config fmt hart (tgtPolicy tgt) exps (tgtWeak tgt) (nmSelfLoops nm) (nmForwardParams nm) (nmFramelessEntry nm) (nmTune nm))
  DirectQX64 -> X64.emitFnX64WithSummary symbols (X64.X64Config (tgtPolicy tgt) exps (tgtWeak tgt) (nmSelfLoops nm) (nmForwardParams nm) (nmTune nm) X64.HartBorrow False)
  DirectRV width hart -> RV.emitFnRVWithSummary symbols (RV.RVConfig width (tgtPolicy tgt) hart exps (tgtWeak tgt) (nmSelfLoops nm))
  DirectX64 fmt -> X64.emitFnX64WithSummary symbols (X64.X64Config (tgtPolicy tgt) exps (tgtWeak tgt) (nmSelfLoops nm) (nmForwardParams nm) (x64Tune nm) (if fmt == MachO then X64.HartTlvMachO else X64.HartTls) (nmX64Ra nm))
  where exps=symbolNames symbols

-- C9 stage 1 (docs/perf/2026-11-17-REGALLOC-DESIGN.md): hosted x86-64
-- keeps the register parameters through the entry and shrink-wraps the
-- callee saves; the entry split runs before selection for it.  A QOS app
-- (DirectQX64) and the other targets keep their own switches.
x64Frames :: NativeMode -> Bool
x64Frames nm = nmX64Ra nm && case nmBackend nm of
  Just (DirectX64 _) -> True
  _ -> False

x64Tune :: NativeMode -> Tune
x64Tune nm
  | x64Frames nm = (nmTune nm) {tuneShrinkWrap = True}
  | otherwise = (nmTune nm) {tuneSplit = False}

type KernelInventory = WriterT ([(String,SpecPlan,Int)],[String]) (Cache.State PlanCache)

nativeSelect :: Maybe (M.Map String FunctionBuilder) -> S.Set String -> Target -> Bool -> NativeMode -> ProductParameters -> ScalarSignatures -> M.Map String Int -> SymbolPolicy -> Prog -> Prog -> ([(String, SpecPlan)], M.Map String NativeFn, [(String, String)], [String], [Heap.Equation], TypedUse, LoweredIR)
nativeSelect plans placed tgt spec nm products sigs ext exps prog emitted =
  (\(a,b,c,d,e) -> (a,b,c,declineNotes ++ d,e,typedUse,loweredIR)) $ case verifySummariesWidth (policyWidth (tgtPolicy tgt)) initialFacts >> verifySummariesWidth (policyWidth (tgtPolicy tgt)) finalFacts of
    Left err -> error ("typed-ir: " ++ err)
    Right () -> case nmBackend nm of
      Nothing -> ([], M.empty, [(n, "no typed-IR native backend for " ++ nmTargetName nm) | n <- M.keys emitted], [], [])
      Just backend ->
        let results = shallowResults
            -- the shallow-leaf policy (StackCheckShallow) applies only to
            -- functions C cannot enter: one whose static PAP the unit takes
            -- (OFunValue: fpr_apply* and the actor entry call it from C),
            -- a linkable symbol (other units take its PAP, the module
            -- table, library exports), main (the runtime's entry), and a
            -- nullary definition keep the check. When any function of the
            -- unit is not lowered here (a fallback), every entry keeps it.
            -- The bound is in Codegen.Target.Common.shallowEntry.
            shallowOn = polStackCheck (tgtPolicy tgt) == StackCheckShallow
            checked = tgt {tgtPolicy = (tgtPolicy tgt) {polStackCheck = StackCheckEveryEntry}}
            entered =
              S.unions [S.fromList [v | b <- fnBlocks f, Instr _ (OFunValue v) <- bInstrs b] | f <- M.elems lowered]
                <> symbolNames exps <> S.singleton "main" <> S.fromList [n | (n, (ps, _)) <- M.toList emitted, null ps]
            resultsWith pick = [(n, emitNative (pick n) nm exps backend f) | (n, f) <- M.toList finalFacts]
            perFunction = resultsWith (\n -> if shallowOn && S.member n entered then checked else tgt)
            shallowResults
              | shallowOn, not (null failures) || not (null [() | (_, Left _) <- perFunction]) = resultsWith (const checked)
              | otherwise = perFunction
            errors = [n ++ ": " ++ e | (n, Left e) <- results, "compiler error: " `isPrefixOf` e]
            refusals = [(n, e) | (n, Left e) <- results, not ("compiler error: " `isPrefixOf` e)]
            accepted = M.fromList [(n, nf) | (n, Right nf) <- results]
            heapFacts
              | not (tgtHeapProof tgt) = []
              | DirectRV W64 RV.HartTp <- backend,
                polProfile (tgtPolicy tgt)==BuiltinArc, not (polFuel (tgtPolicy tgt)),
                polStackCheck (tgtPolicy tgt)==StackStatic = concat
                  [Heap.fromFn (visibilityFor (tgtWeak tgt) exps n==WeakSymbol) f
                  | (n,f)<-M.toList lowered,M.member n accepted]
              | otherwise = error "heap proof requires builtin RV64 ARC fixed-stack selection"
            declined = failures ++ refusals
            nativeNote nf = "typed-ir-backend: " ++ nfName nf ++ " native (frame " ++ nfFrameDescription nf ++ ", native-insns-v1 segmax=" ++ bound (rSegMax (nfReport nf)) ++ " exittail=" ++ bound (rExitTail (nfReport nf)) ++ " ccalls=" ++ show (rCCalls (nfReport nf)) ++ ")"
            bound = maybe "UNBOUNDED" show
            unbounded = [n | polFuel (tgtPolicy tgt), (n, nf) <- M.toList accepted, rSegMax (nfReport nf) == Nothing]
         in if not (null errors)
              then error ("typed-ir backend: " ++ intercalate "; " errors)
              else case nmGranularity nm of
                PerFunction ->
                  ( kernelsOf accepted, accepted,
                    declined ++ [(n, "native-insns-v1 is UNBOUNDED: a cycle without a safepoint") | n <- unbounded],
                    ("typed-ir-backend: native " ++ show (M.size accepted) ++ "/" ++ show (M.size emitted) ++ " functions (per-function)")
                      : map nativeNote (M.elems accepted) ++ ["typed-ir-backend: " ++ n ++ " fallback: " ++ r | (n, r) <- declined], heapFacts
                  )
                WholeUnit
                  | null declined && null unbounded ->
                      ( kernelsOf accepted, accepted, [],
                        ("typed-ir-backend: native " ++ show (M.size accepted) ++ "/" ++ show (M.size emitted) ++ " functions (whole unit)")
                          : map nativeNote (M.elems accepted), heapFacts
                      )
                  | otherwise ->
                      let reasons = declined ++ [(n, "native-insns-v1 is UNBOUNDED: a cycle without a safepoint") | n <- unbounded]
                          why = "whole-unit fallback: " ++ show (length reasons) ++ " of " ++ show (M.size emitted) ++ " functions declined"
                       in ( [], M.empty,
                            reasons ++ [(n, why) | n <- M.keys emitted, n `notElem` map fst reasons],
                            ("typed-ir-backend: native 0/" ++ show (M.size emitted) ++ " functions (" ++ why ++ ")")
                              : ["typed-ir-backend: " ++ n ++ " fallback: " ++ r | (n, r) <- reasons], []
                          )
  where
    -- One lowering (docs/2026-12-07-PIPELINE-STEP-6-ONE-LOWERING.md): a
    -- compile hands every function's typed lowering (`Just`), and each is
    -- emitted from it. A function without one that stands is a compiler
    -- error; there is no erased lowering to fall back to and nothing is
    -- lowered twice. `Nothing` is the other input this takes: Core that is
    -- itself the ownership plan (the ARC profile's, written by Arc.hs after
    -- representation selection) or an IR test's, lowered by the shared
    -- emission core.
    lowerCore defs = lowerProgram (tgtPolicy tgt) sigs lookupProg defs ext (M.union kernelPrims (foreignEntries tgt))
    checkedBodies = Cache.evalState (M.traverseWithKey build (M.restrictKeys (fromMaybe M.empty plans) (M.keysSet emitted))) M.empty
    build n make = case make (planRewrites tgt) of
      Left why -> error ("typed-ir: " ++ n ++ ": " ++ why)
      Right body -> runWriterT (visitKernels (selectSite n) body)
    typed = M.mapWithKey lowerChecked checkedBodies
    lowerChecked n (body,_) = case lowerPrepared body (M.union kernelPrims (foreignEntries tgt)) of
      Left why -> error ("typed-ir: " ++ n ++ ": " ++ why)
      Right fn -> fn
    authoritative = M.keysSet (M.filterWithKey standing typed) `S.union` variantFns
    -- Variant returns are made on typed Core (Core.Typed.VariantReturns) and
    -- written only by the typed lowering: a twin's erased body still builds
    -- its constructors, and a site's erased body reads a cell. A twin, or a
    -- function that calls one, is emitted from its typed lowering, and has
    -- to have one.
    variantFns = M.keysSet (M.filterWithKey (\n (_, b) -> isVariantTwin n || any isVariantTwin (freeVars b)) eligible)
    variantMissing = [n | n <- S.toList variantFns, M.notMember n typed]
    -- Region placement must be accounted for, and the selected body must
    -- match the kernel rewrite.
    standing n _ = S.notMember n placed && M.lookup n eligible == M.lookup n sourceDefs
    chooseKernel = vectorPlanner (tgtFusion tgt) (checkedKinds prog products) columns prog
    columns name index shape = case M.lookup name prog of
      Just (params,_) -> parameterColumnKinds products name params index shape
      Nothing -> M.empty
    supported plan = (tgtW tgt == 8 && tgtFloatInline tgt) || not (specUsesFloat prog plan)
    unplanned = M.keys (M.withoutKeys eligible authoritative)
    (lowered0, loweringFailures)
      | not (null variantMissing) = error ("typed-ir: variant returns without a typed lowering: " ++ intercalate ", " variantMissing)
      | Nothing <- plans = lowerCore eligible
      | not (null unplanned) = error ("typed-ir: no typed lowering stands for: " ++ intercalate ", " unplanned)
      | otherwise = (M.restrictKeys typed authoritative, [])
    typedUse = TypedUse
      { tuTyped = S.toAscList (authoritative `S.difference` variantFns),
        tuVariant = S.toAscList variantFns,
        tuCore = maybe (M.keys eligible) (const []) plans,
        tuRefused = loweringFailures }
    -- The same Core equivalences the ownership-aware generator uses,
    -- before typed lowering. In particular a nullary constructor remains
    -- an immortal object, while effectful nullary definitions remain calls.
    normalizedArc (ps,b) = (ps,normIn (S.fromList ps) b)
    lookupProg = if tgtArc tgt then M.map normalizedArc prog else prog
    -- The direct backend must not silently replace an enabled specialized
    -- column loop with generic per-element apply.  A specialisation site is
    -- rewritten into a native kernel call using the generated-code ABI.
    -- Both callers and kernels lower independently to typed CFGs;
    -- (docs/2026-10-22-TYPED-IR-KERNELS.md).  Uses the shared planner gates.
    coreBodies = Cache.evalState (M.traverseWithKey inventory emitted) M.empty
    inventory owner (ps,b) = do
      (body,reports) <- runWriterT (kernelSites owner (S.fromList ps) b)
      pure ((ps,body),reports)
    (sourceDefs, reports) = case plans of
      Nothing -> (M.map fst coreBodies,M.map snd coreBodies)
      Just _ -> (emitted,M.map snd checkedBodies)
    sitesByOwner = M.map fst reports
    declineNotes = concatMap snd (M.elems reports)
    eligible = M.map prepare sourceDefs
    prepare def@(ps,b)
      | tgtArc tgt = normalizedArc def
      | otherwise = (ps, if tgtIndexedMemory tgt && not (tgtFuel tgt || tgtArc tgt)
          then indexedMemory (M.keysSet prog `S.union` M.keysSet ext) (S.fromList ps) b else b)
    failures = loweringFailures
    kernelPrims = M.fromList [(kernelName sym, Prim arity (Just sym) Nothing) | sites <- M.elems sitesByOwner, (sym,_,arity) <- sites]
    kernelsOf accepted = M.toList (M.fromList [(sym,plan) | (n, sites) <- M.toList sitesByOwner, M.member n accepted, (sym,plan,_) <- sites])
    -- Different capture layouts can specialize the same source callback to
    -- different projections. Share a symbol precisely when the plans agree.
    -- The inventory reads plans only. Resolving their symbols is a later step.
    variants = M.map (nub . reverse) (M.fromListWith (++)
      [(specSymbol p,[p]) | sites <- M.elems sitesByOwner, (_,p,_) <- sites])
    kernelSymbol plan = do
      let base = specSymbol plan
      plansForName <- M.lookup base variants
      index <- elemIndex plan plansForName
      pure (if index == 0 then base else base ++ "__variant_" ++ show index)
    kernelName sym = "$vkernel:" ++ sym
    -- every site, innermost arguments first, in source evaluation order
    selectSite :: String -> S.Set String -> Core -> KernelInventory (Maybe (KernelInventory String,[Core]))
    selectSite owner bound e = do
      candidate <- lift (chooseKernel (`S.member` bound) e)
      case candidate of
        Just (plan,args) | spec && supported plan ->
          let sym = fromMaybe (error "missing admitted vector kernel") (kernelSymbol plan)
              publish = tell ([(sym,plan,length args)],[]) >> pure sym
          in pure (Just (publish,args))
        _ -> tell ([],kernelDecline spec prog owner bound e (supported . fst <$> candidate)) >> pure Nothing

    kernelSites :: String -> S.Set String -> Core -> KernelInventory Core
    kernelSites owner bound e = do
      let walk = kernelSites owner bound
      choice <- selectSite owner bound e
      case choice of
        Just (publish,args) -> do
          args' <- traverse walk args
          sym <- publish
          pure (foldl CApp (CVar (kernelName sym)) args')
        Nothing ->
          case e of
            CApp a b -> CApp <$> walk a <*> walk b
            CLet x a b -> CLet x <$> walk a <*> kernelSites owner (S.insert x bound) b
            CIf c t f -> CIf <$> walk c <*> walk t <*> walk f
            CMk t v fs -> CMk t v <$> traverse walk fs
            CTagEq t v x -> CTagEq t v <$> walk x
            CProj i x -> CProj i <$> walk x
            CLam ps b -> CLam ps <$> kernelSites owner (S.union bound (S.fromList ps)) b
            _ -> pure e
    -- the simplification passes (Codegen.Simplify), each verified; a
    -- failure is a compiler error
    initialFacts = M.map summarize lowered0
    inlinedFacts
      | polProfile policy == BuiltinArc || (polProfile policy `elem` [HostedBase, QosApp] && policyWidth policy == W64) =
          inlineSummaries callPolicy initialFacts
      | otherwise = initialFacts
      where
        policy = tgtPolicy tgt
        callPolicy = if polProfile policy == BuiltinArc then OwnershipCalls else LoopCalls
    (simplifiedFacts, removed) = either (\e -> error ("typed-ir: " ++ e)) id
      (Simplify.simplifySummaries (Simplify.policyOptions (tgtPolicy tgt)) inlinedFacts)
    loweredIR = LoweredIR lowered0 inlinedFacts simplifiedFacts removed loweringFailures
    finalFacts
      | x64Frames nm = splitWith (\op -> callLike op && not (preservedOnX64 op))
      | nmSplitEntry nm = splitWith callLike
      | otherwise = simplifiedFacts
    splitWith clobbers = M.map (\s -> carry s (splitEntrySummary clobbers s)) simplifiedFacts
    lowered = M.map summaryFn finalFacts

emitProgram :: Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> S.Set String -> S.Set String -> Prog -> (String, [String])
emitProgram tgt rvv spec exports ext exps elide prog0 =
  let e = emitProgramWith tgt rvv spec exports ext exps elide prog0
   in if null (emRefusals e) then (unlines (emNative e ++ emData e), emNotes e)
      else error ("typed-ir: native emission refused: "++show (emRefusals e))

emitProgramWith :: Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> S.Set String -> S.Set String -> Prog -> Emission
emitProgramWith tgt rvv spec exports ext exps=emitProgramWithSymbols tgt rvv spec exports ext (publicSymbols exps)

emitProgramWithSymbols :: Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> SymbolPolicy -> S.Set String -> Prog -> Emission
emitProgramWithSymbols=emitProgramWithImports M.empty

-- Read-only import templates inform fusion/vector plans without becoming
-- owned definitions or acquiring another static PAP in this artifact.
emitProgramWithImports :: Prog -> Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> SymbolPolicy -> S.Set String -> Prog -> Emission
emitProgramWithImports=emitCheckedProgramWithImports S.empty

-- Width of the private register-result convention. Other profiles and RV32
-- retain the tagged ABI. Each admitted backend supplies eight private words.
productBackendWidth :: Maybe NativeBackend -> Int
productBackendWidth = \case
  Just (DirectA64 _ _) -> 8
  Just (DirectX64 _) -> 8
  Just (DirectRV W64 _) -> 8
  _ -> 0

emitCheckedProgramWithImports :: S.Set String -> Prog -> Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> SymbolPolicy -> S.Set String -> Prog -> Emission
emitCheckedProgramWithImports=emitProductProgramWithImports emptyProductParameters

emitProductProgramWithImports :: ProductParameters -> S.Set String -> Prog -> Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> SymbolPolicy -> S.Set String -> Prog -> Emission
emitProductProgramWithImports = emitTypedProductProgramWithImports Nothing S.empty

-- Builders receive the final kernel sites and primitive table before lowering.
-- A Core-only input is used for the ARC ownership program and IR tests.
emitTypedProductProgramWithImports :: Maybe (M.Map String FunctionBuilder) -> S.Set String -> ProductParameters -> S.Set String -> Prog -> Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> SymbolPolicy -> S.Set String -> Prog -> Emission
emitTypedProductProgramWithImports = emitWithStackAdapters []

emitWithStackAdapters :: [Stack.Frame] -> Maybe (M.Map String FunctionBuilder) -> S.Set String -> ProductParameters -> S.Set String -> Prog -> Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> SymbolPolicy -> S.Set String -> Prog -> Emission
emitWithStackAdapters adapters typed placed products checked imports tgt rvv spec exports ext symbols elide prog0 =
  let -- The erased program is read as it is: for vector kernel sites,
      -- callback kinds, static data and names. No erased optimizer runs;
      -- the let normalization and string building it made are the typed
      -- plan's own rewrites (planRewrites).
      prog = prog0
      -- (the erased optimizer made scalar workers once; none are left)
      workerSigs = M.empty
      emitted = M.withoutKeys prog elide
      nm = fromMaybe (error "typed-ir: no native backend selected") (tgtNative tgt)
      context=prog `M.union` imports
      -- checked callback kinds for the vector planner (P2 bridge slice 5)
      (requests,nativeFns,failures,notes,heapFacts,typedUse,loweredIR) = nativeSelect typed placed tgt spec nm products workerSigs ext symbols context emitted
      (kernels,kernelFailures,kernelNotes) = emitSpecs tgt rvv ext symbols context typed (irFunctions loweredIR) requests
      allFns = M.elems nativeFns ++ kernels
      strings = M.elems (M.fromList [(stringLabel str,str) | nf <- allFns,str <- nfStrings nf])
      floats = S.toList (S.fromList (concatMap nfBoxedFloats allFns))
      bigInts = S.toList (S.fromList (concatMap nfBigInts allFns))
      format = case nmBackend nm of Just (DirectA64 fmt _) -> fmt; Just (DirectX64 fmt) -> fmt; _ -> ELF
      frames = if tgtStackReport tgt then map nfStack allFns else []
      stackProof = Stack.evidence (frames ++ adapters)
      stackLines = Stack.evidenceLines stackProof (map Stack.frameSymbol frames)
      fnText = concatMap nfLines allFns ++ stackLines
      -- the ticks' register-saving slow path, once per unit that ticks
      -- (from the selected code: scanning the text for the wrapper's name
      -- would hold the whole unit's text in memory)
      fuelWrapper
        | not (any nfTicks allFns) = []
        | otherwise = case nmBackend nm of
            -- the frameless entry's stack-check wrapper rides with the tick
            -- wrapper: every hosted profile that ticks also checks the stack
            Just (DirectA64 fmt _) -> A64.fuelSaveWrapper fmt ++ (if nmFramelessEntry nm then A64.stackGrowWrapper fmt else [])
            Just (DirectX64 fmt) -> X64.fuelSaveWrapper (if fmt == MachO then X64.HartTlvMachO else X64.HartTls)
            Just DirectQX64 -> X64.fuelSaveWrapper X64.HartBorrow
            Just (DirectRV width _) -> RV.fuelSaveWrapper width
            Nothing -> error "typed-ir: a tick without a native backend"
      -- the inline bump's register-saving refill, once per unit that bumps
      allocWrapper
        | not (any nfBumps allFns) = []
        | otherwise = case nmBackend nm of
            Just (DirectA64 fmt _) -> A64.allocSaveWrapper fmt
            Just (DirectX64 fmt) -> X64.allocSaveWrapper (if fmt == MachO then X64.HartTlvMachO else X64.HartTls)
            Just DirectQX64 -> error "typed-ir: an inline bump in a loaded QOS app"
            Just (DirectRV _ _) -> RV.allocSaveWrapper
            Nothing -> error "typed-ir: an inline bump without a native backend"
      -- C9 stage 1: hosted x86-64 entry checks keep the arguments through
      -- a unit-local stack-grow wrapper
      growWrapper = case nmBackend nm of
        Just (DirectX64 fmt) | x64Frames nm, not (null allFns) -> X64.stackGrowWrapper (if fmt == MachO then X64.HartTlvMachO else X64.HartTls)
        _ -> []
      nativeText = RV.rvvPreamble rvv ++ ["    .text","    .balign 4",""] ++ fnText ++ fuelWrapper ++ allocWrapper ++ growWrapper
        ++ (if null strings then [] else rodataDirective format : concatMap (stringObjectWidth (policyWidth (tgtPolicy tgt)) format) strings)
        ++ (if null floats then [] else rodataDirective format : concatMap (uncurry boxedFloatObject) floats)
        ++ (if null bigInts then [] else rodataDirective format : concatMap (bigIntObject (policyWidth (tgtPolicy tgt)) format) bigInts)
      dat = NativeData.emitStaticDataWithLayout format (policyWidth (tgtPolicy tgt)) (tgtArc tgt) (tgtWeak tgt) exports symbols
              (if polProfile (tgtPolicy tgt) `elem` [Builtin,Builtin32,BuiltinArc] then Nothing else Just (".Lfpr_layout_table",if polCompactCells (tgtPolicy tgt) then 8 else 16)) emitted
              (S.fromList (concatMap nfNullaries allFns))
   in Emission
      { emNotes = kernelNotes ++ typedIrNotes (tgtTypedIr tgt) (tgtPolicy tgt) (M.size emitted) loweredIR ++ notes,
        emNative = nativeText,
        emNativeNames = M.keys nativeFns,
        emHeapEquations = if tgtHeapProof tgt then heapFacts else [],
        emInstructionReports = [(nfName f, nfReport f) | f <- allFns],
        emStackEvidence = stackProof,
        emScalarFallbacks = failures,
        emRefusals = failures ++ kernelFailures,
        emData = dat,
        emTypedUse = typedUse }

-- Explain the admission decision made at this site, including imported callbacks.
kernelDecline :: Bool -> Prog -> String -> S.Set String -> Core -> Maybe Bool -> [String]
kernelDecline spec prog owner bound e decision = case spineOf e of
  (CVar op, args)
    | Just n <- lookup op [("Vec.map", 2), ("Vec.mapAs", 3), ("Vec.filter", 2), ("Vec.fold", 3)],
      length args == n, -- FULL spines only: a partial spine is
      -- just the inside of the real call, not a site
      fe : _ <- (if op == "Vec.mapAs" then drop 1 args else args),
      (CVar f, caps) <- spineOf fe,
      M.member f prog,
      not (S.member f bound) ->
        case decision of
          Nothing ->
            [ "vec note: " ++ op ++ " over `" ++ f ++ "`" ++ capsNote caps ++ " (in " ++ owner
                ++ ") runs in the GENERIC apply tier -- " ++ why op f caps
            ]
          Just supported
            | not supported ->
                [ "vec note: " ++ op ++ " over `" ++ f ++ "` (in " ++ owner
                    ++ ") uses generic C callbacks in software-float mode"
                ]
            | not spec ->
                [ "vec note: " ++ op ++ " over `" ++ f ++ "` (in " ++ owner
                    ++ ") runs in the GENERIC apply tier -- a column loop"
                    ++ " accepts this site, but the specialization tier is"
                    ++ " OFF on this target"
                ]
            | otherwise -> []
  _ -> []
  where
    returnsRecord g = case M.lookup g prog of
      Just (_, b) -> endsInRecord b
      Nothing -> False
    endsInRecord = \case
      CLet _ _ b -> endsInRecord b
      CIf _ t f -> endsInRecord t || endsInRecord f
      CMk _ _ (_ : _) -> True
      _ -> False
    capsNote [] = ""
    capsNote cs = " with " ++ show (length cs) ++ " capture" ++ (if length cs == 1 then "" else "s")
    why op f caps
      | op == "Vec.map", returnsRecord f, length caps > 1 =
          "a record map's column kernel takes ONE capture: a record of the scalars it needs, whose fields the element fn projects"
      | op == "Vec.map", returnsRecord f =
          "a record map's fields did not dualize: they may use literals, + - * / and comparisons, if and let over the element's fields and a captured record's fields (a capture used whole escapes); a call the dualizer could not inline, a top-level constant or a nested record declines"
      | arithClosure prog [f] == Nothing =
          "the element fn is not a closed arithmetic/record dual, so no column loop specializes this site"
      | not (null caps), length caps + 1 > 8 = "the element fn takes " ++ show (length caps) ++ " captures; the kernels pass at most 7 ahead of the element"
      | otherwise = "callback input/output kinds or layout do not admit this column kernel"


-- The first specialization keeps the established private kernel symbol.
specSymbol :: SpecPlan -> String
specSymbol p = case wfoldG p of
  Just g -> "fpr_vspec_wfold_" ++ mangleName (spFn p) ++ "_" ++ mangleName g
  Nothing -> "fpr_vspec_" ++ mangleName (operationKey (spOp p)) ++ "_" ++ mangleName (spFn p)

simdPlan :: Target -> Prog -> SpecPlan -> Maybe (K.SimdExpr, Int)
simdPlan tgt prog p = do
  if tgtSimd tgt && spOp p == ScalarOp Map then Just () else Nothing
  (params,b) <- M.lookup (spFn p) prog
  if length params == spCaps p + 1 then Just () else Nothing
  (body,ticks) <- expandKernel prog 12 b
  kind <- case spKinds p of
    Just (ks,out) | out `elem` [KI,KD], length ks == length params, all (==out) ks -> Just out
    _ -> Nothing
  expr <- simdExprOf kind (init params) (last params) body
  let budget = case tgtNative tgt >>= nmBackend of Just (DirectX64 _) -> 7; Just DirectQX64 -> 7; _ -> 15
  if simdRegisters expr <= budget then Just () else Nothing
  either (const Nothing) (const (Just (expr,ticks))) (simdExprOk (kind == KI) expr)

-- The lane, matching scalar captures and literals, with Int + - or F64 + - *.
simdExprOf :: Kind -> [String] -> String -> Core -> Maybe K.SimdExpr
simdExprOf kind caps prm body = evalStateT (go env0 body) (0 :: Int)
  where
    env0 = M.insert prm K.SLane (M.fromList (zip caps (map K.SCapture [0..])))
    reg = do n <- get; if n >= 15 then lift Nothing else put (n+1)
    go env e | Just bits <- floatLitBits e, kind == KD = reg >> pure (K.SConst bits)
    go env (CInt n) | kind == KI = reg >> pure (K.SConst n)
    go env (CVar n) = do
      e <- lift (M.lookup n env)
      case e of K.SCapture _ -> reg; _ -> pure ()
      pure e
    go env (CLet x a b) = do v <- go env a; go (M.insert x v env) b
    go env e | (CVar op,[a,b]) <- spineOf e = do
      x <- go env a; y <- go env b; reg
      case (kind, op) of
        (KI,"+") -> pure (K.SInt Add x y)
        (KI,"-") -> pure (K.SInt Sub x y)
        (KD,"F64.+") -> pure (K.SFloat FAdd x y)
        (KD,"F64.-") -> pure (K.SFloat FSub x y)
        (KD,"F64.*") -> pure (K.SFloat FMul x y)
        _ -> lift Nothing
    go _ _ = lift Nothing

typedKernelPlan :: String -> SpecPlan -> Either String K.Kernel
typedKernelPlan sym p
  | Just pipeline <- pipelineOf p = Right (K.Kernel sym (planCapKinds p) (pipeElement pipeline)
      (pipeAccumulator pipeline) [K.Stage op f caps | (op,f,caps) <- pipeStages pipeline] Nothing False)
  | ScalarOp op <- spOp p, spScalar p,
    spSoa p == Nothing, spMv p == Nothing =
      let k = spCaps p
          kinds = planCapKinds p
          element = case spKinds p of Just (ks,_) -> last ks; _ -> KI
          accKind = case spKinds p of Just (ks,_) -> ks !! k; _ -> KI
          folding = spOp p == ScalarOp Fold
       in Right (K.Kernel sym (kinds ++ [accKind | folding]) element
            (if folding then Just (k,accKind) else Nothing) [K.Stage op (spFn p) [0..k-1]] Nothing False)
  -- the write-back fold Vec.fold f z (Vec.map g v): one pass that stores
  -- g(el) and folds f over it, the pipeline shape with map then fold
  | Just g <- wfoldG p, Just (ks@(k0 : _), _) <- spKinds p, spScalar p =
      Right (K.Kernel sym [k0] (last ks) (Just (0, k0)) [K.Stage Map g [], K.Stage Fold (spFn p) []] Nothing False)
  | otherwise = Left ("typed " ++ operationKey (spOp p) ++ " record/SIMD kernel not implemented")

-- Column admission supplies the same expression plans as source functions.
-- Only the generated names, parameter lists and kernel wiring are new here.
typedRecordPlan :: Target -> String -> SpecPlan -> Either String (K.RecordKernel, M.Map String ([String],TE))
typedRecordPlan tgt sym p
  | Just mp <- spMv p, Just sigs <- mvKinds mp = do
      let kinds = concat [out:ks | (ks,out) <- sigs]
      unless (all (`elem` [KI,KD,KS]) kinds) (Left "typed record map supports Int/F64/F32 fields")
      when (tgtW tgt == 4 && any (`elem` kinds) [KD,KS]) (Left "RV32 float record columns use boxed values")
      let fields = [(dual ++ "_" ++ show i,ms,cs,body) | (i,((ms,cs),body)) <- zip [0::Int ..] (mvFields mp)]
          defs = M.fromList [(f,(ps,projectedBody body)) | (f,_,_,(ps,body)) <- fields]
          hasCap = spCaps p == 1
      pure (K.RecordKernel sym (spFn p) [] hasCap (mvTid mp) (zip [0..] (map snd sigs))
            (K.RecordMap [(f,ms,cs) | (f,ms,cs,_) <- fields]) False,defs)
  | Just (cs,ps,b,shape) <- spSoa p, Just (ks,out) <- spKinds p,
    spOp p `elem` [ScalarOp Fold,RecordFilter] =
      let foldOp = spOp p == ScalarOp Fold
          ncaps = spCaps p
          columnKinds = drop (ncaps + if foldOp then 1 else 0) ks
          op = if foldOp then K.RecordFold dual out else K.RecordFilter dual
       in Right (K.RecordKernel sym (spFn p) (take ncaps ks) False shape (zip cs columnKinds) op
                   (foldOp && ncaps == 0 && isGpuPairSum p),
                 M.singleton dual (ps,projectedBody b))
  | otherwise = Left ("typed " ++ operationKey (spOp p) ++ " record/SIMD kernel not implemented")
  where dual = "$record:" ++ sym

emitSpecs :: Target -> Bool -> M.Map String Int -> SymbolPolicy -> Prog -> Maybe (M.Map String FunctionBuilder) -> Program -> [(String,SpecPlan)] -> ([NativeFn],[(String,String)],[String])
emitSpecs tgt rvv ext exps prog typed selected requested =
  let prepare (sym,p) = do
        (builder, extra, roots) <- case spOp p of
         LayoutMap layout -> pure (const (K.mapAsKernelSummary (tgtPolicy tgt) (K.MapAsKernel sym (spFn p) (spCaps p) layout)), M.empty, [])
         _ -> if isJust (spSoa p) || isJust (spMv p)
          then do
            (kernel,defs) <- typedRecordPlan tgt sym p
            pure (\callbacks -> K.recordKernelSummary (tgtPolicy tgt) callbacks kernel, defs, M.keys defs)
          else do
            kernel0 <- typedKernelPlan sym p
            let kernel = kernel0 {K.kernelSimd = simdPlan tgt prog p,
                                  K.kernelRvvSum = rvv && spRvv p == Just RvvFoldSum && spScalar p && spCaps p == 0}
            pure (\callbacks -> K.kernelSummary (tgtPolicy tgt)
                    (if isJust (pipelineOf p) && not (tgtPipelineInline tgt) then M.empty else callbacks) kernel,
                  M.empty, [f | K.Stage _ f _ <- K.kernelStages kernel])
        let names = spClosure p <> S.fromList roots
            projected = M.mapWithKey (prepareColumns (tgtPolicy tgt) prog ext) extra
            bodies = M.union (M.map emitPrepared projected) callbackBodies
        callbacks <- K.kernelCallbacks <$> traverse id (M.restrictKeys bodies names)
        fn <- builder callbacks
        pure (fn,M.elems callbacks)
      prepared = [(pair,prepare pair) | pair <- requested]
      nativeResults nm backend =
        let emit = emitNative tgt nm exps backend
            -- Private calls can be rewritten differently in different closures.
            -- Share emission by the complete converted CFG within this target.
            callbacks = ML.fromSet (emit . summarize) (S.fromList [cb | (_,Right (_,cbs)) <- prepared, cb <- cbs])
            finish (fn,cbs) = do
              kernel <- emit fn
              private <- traverse (callbacks ML.!) cbs
              let nfs = kernel : private
              if polFuel (tgtPolicy tgt) && any ((== Nothing) . rSegMax . nfReport) nfs
                then Left "native-insns-v1 is UNBOUNDED"
                else Right nfs
         in [(pair,plan >>= finish) | (pair,plan) <- prepared]
      -- A callback shared by several kernels has one original CFG. Imported
      -- and elided definitions acquire it on demand from their checked owner.
      callbackBodies = M.union (M.map Right selected) (ML.mapWithKey external prog)
      emitPrepared body = lowerPrepared body (foreignEntries tgt)
      external n def = case typed of
        Just builders -> case M.lookup n builders of
          Just make -> make (planRewrites tgt) >>= emitPrepared
          Nothing -> Left ("missing typed kernel callback: " ++ n)
        Nothing -> lowerFn (tgtPolicy tgt) M.empty prog ext (foreignEntries tgt) n def
      results = case tgtNative tgt of
        Just nm | Just backend <- nmBackend nm -> nativeResults nm backend
        _ -> [(pair,Left "typed backend unavailable") | pair <- requested]
      errors = [sym ++ ": " ++ e | ((sym,_),Left e) <- results, "compiler error:" `isPrefixOf` e]
      natives = M.elems (M.fromList [(nfName nf,nf) | (_,Right nfs) <- results, nf <- nfs])
      -- the planned raw-word kinds, so a test can see which signature won
      notes = ["typed-ir-kernel: " ++ sym ++ either (" refused: " ++) (const " native") result ++ kindsNote plan
              | ((sym,plan),result) <- results]
      kindsNote plan = maybe "" (\(ks,k) -> " kinds=" ++ intercalate "," (map show ks) ++ "->" ++ show k) (spKinds plan)
   in if null errors then (natives,[(sym,reason) | ((sym,_),Left reason) <- results],notes)
      else error ("typed-ir kernel: " ++ intercalate "; " errors)

-- Normalize synthesized callbacks before SIMD selection, retaining the number
-- of callback entry ticks. Depth and register budgets decline to scalar code.
expandKernel :: Prog -> Int -> Core -> Maybe (Core,Int)
expandKernel prog depth e
  | Just _ <- floatLitBits e = Just (e,0)
  | depth <= 0 = Nothing
  | otherwise = case spineOf e of
      (CVar f,args@(_:_)) | Just (ps,b) <- M.lookup f prog, length ps == length args -> do
        (body,n) <- expandKernel prog (depth-1) (foldr (\(p,a) rest -> CLet p a rest) b (zip ps args))
        pure (body,n+1)
      _ -> case e of
        CApp a b -> do (x,n) <- expandKernel prog depth a; (y,m) <- expandKernel prog depth b; pure (CApp x y,n+m)
        CLet x a b -> do (v,n) <- expandKernel prog depth a; (body,m) <- expandKernel prog depth b; pure (CLet x v body,n+m)
        _ -> Just (e,0)
