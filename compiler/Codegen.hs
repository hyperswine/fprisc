{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE TupleSections #-}

-- Core planning and typed native generation for RV32/RV64, AArch64 and x86-64.
-- All executable functions and column kernels pass through verified typed IR.
-- Static PAPs, constructor constants and module registries have a separate
-- native data owner. Refusals are diagnostics; no text translator is retained.

module Codegen (emitProgram, emitProgramWith,emitProgramWithSymbols,emitProgramWithImports,emitCheckedProgramWithImports,emitProductProgramWithImports, emitTypedProductProgramWithImports, TypedUse (..), Emission (..), NativeMode (..), NativeBackend (..), Granularity (..), Strict (..), externals, Target (..), rv64, rv32, codegenRev, productBackendWidth, foreignEntries, normalizesLiterals, planRewrites) where
-- NOTE: emitProgram's `spec` flag gates Vec.map/filter/fold loop
-- specialization. All scalar backends support the shared saved-register
-- convention; x64 uses its XMM shadow bank for s6..s11.

import Modules (ModExport (..))
import Compiler.Options (Granularity(..), Strict(..))

import Control.Monad (when, unless)
import Control.Monad.State.Strict (evalStateT,get,put,lift)
import Data.List (intercalate, isPrefixOf, sort)
import qualified Codegen.Heap as Heap
import qualified Codegen.Target.A64 as A64
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Text.Read (readMaybe)
import Data.Maybe (fromMaybe, isJust)
import Codegen.IR (Fn (..), Block (..), Instr (..), Op (OFunValue), Width (..), ArithOp (..), FloatOp (..), simdRegisters)
import qualified Codegen.NativeData as NativeData
import qualified Codegen.Kernel as K
import Codegen.Lower (lowerProgram, Prim (..))
import qualified Codegen.Simplify as Simplify
import Codegen.InlineCalls (inlineCalls)
import Codegen.Split (splitEntryValues, splitEntryValuesWith, callLike, preservedOnX64)
import Codegen.Target.Common (Tune (..), noTune, mangleName,SymbolPolicy,publicSymbols,symbolNames,visibilityFor,Visibility(..))
import Codegen.Policy (Profile (..), StackPolicy(..), Policy (..), m2Policy, policyWidth)
import qualified Codegen.Target.X64 as X64
import qualified Codegen.Target.RV as RV
import Codegen.Target.A64 (A64Config (..), HartAccess, NativeFn (..), ObjectFormat (..), emitFnA64WithSymbols)
import Codegen.Target.Common (rodataDirective, stringLabel, stringObjectWidth, boxedFloatObject, bigIntObject)
import Codegen.Bounds (Report (..))
import qualified Codegen.Stack as Stack
import Codegen.Verify (verifyProgramWidth, simdExprOk)
import Codegen.Dump (dumpFn)
import Codegen.Eval (Outcome (..), Failure (..), Event (..), RV (..), evalProgramWidth)
import Compiler.DataLayout (Kind(..))
import Workers (ScalarSignatures, scalarPrimitives)

import Core.Syntax (Core (..), Prog, freeVars)
import Core.Alpha (canonical, substituteLiterals)
import Core.Syntax (productMarker)
import Core.Syntax
import Core.Primitives (corePrims, primArities, entryTickName)
import Core.Opt.Normalize (normIn, indexedMemory)
import Core.Opt.Vector
import Core.Opt.Vector.Plan
import Core.Opt.Pipeline
import Codegen.LowerTyped (Rewrites (..), rewriteErased)
import Core.Typed.VariantReturns (isVariantTwin)
import Core.Opt.ProductParameters

-- bump on ANY change to emitted code: it keys the build/units cache
-- (a unit's content hash names its SOURCE, not its compilation)
codegenRev :: Int
codegenRev = 290 -- owned lists made on typed Core (Core.Typed.OwnedLists, a link stage before regions): a loop that hands `List.map f ps` to its own next turn gets twins `$worker.spine.{loop.N,map,cursor}..` that write each cell over the cell read and a record or tuple element over the old one; a twin loop's region carries the mutating bit; no call region around a call of a twin; 289: trie walker twins on typed Core (Core.Typed.OwnedMaps.trieWalkerTwin): a std/hashmap walker's `nodeWith n i t c2` in a tail tuple becomes `nodeSet i t c2`, and a Tip or More built where the tree is one is written over it; std/hashmap is known by insGo and pair; an empty map may take several functions (`empty hash cmp`); the erased trie twins of Reuse.ListSpine no longer apply; 288: owned maps made on typed Core (Core.Typed.OwnedMaps, a link stage before regions): a std/map that starts empty and is threaded through a loop gets twins `$worker.mapown.{walk,op,loop,entry}..` that write tree nodes and the Map wrapper in place, lowered from typed plans; a twin loop's region carries the mutating bit and the written component (Core.Region.Syntax.mutationBits); no call region around a call of a twin; the erased std/map twins of Reuse.ListSpine no longer apply; 287: a list literal answered is a Cons product (Core.Typed.ProductReturns): a function whose every result is a list literal of one element or more gets a twin `$worker.ret2.NAME` that writes the literal as its first cell; a site keeps its arms but those of other constructors (`Nil`), which never run; the erased return twins of `stopSource` in std/browser go; 286: std/map lookups by a known comparator on typed Core (Core.Typed.MapLookups): a saturated getGo/getOrGo/memberGo call whose comparator is a local, with exactly one candidate of its type among the global comparators of the artifact's empty maps, becomes `if $fnIs c g then walker g .. else walker c ..`, and callback specialization clones the walker with g inlined; the erased Reuse lookup twins (lookupTwins, walkerPlans) go; 285: product-return sites in inlined clause functions (Core.Typed.ProductReturns.readable): a local bound to the call and read as one parameter of a clause match (`Match (FunctionMatch _)`) whose clauses take it apart at that parameter, or do not look at it, and that no other parameter reads, calls the twin, for products of two fields or more; the erased twins of `toast` sites in inventory and of `slice` in the wasm actors go; 284: one-field return twins made on typed Core (Core.Typed.ProductReturns): a function whose every result is one constructor or record of one field gets a twin `$worker.ret1.NAME` that answers the field as an ordinary value; a pattern binding, a `case` (arms of other constructors go) or a local read only by its field or cases calls the twin; the erased `ret1` twins go; 283: list literals taken apart after TRMC (Core.Typed.CaseKnown.caseKnownAfterTrmcClosed, in the TRMC stage, where TRMC built an append): the case of known constructor knows a list literal as a constructor, and a local bound to a constructor or list literal and read only as the scrutinee of cases gets a local per field that is not a local or a literal; the erased `$worker.ret2.Cons` twins of literals go; 282: product twins of code entries with captures (Core.Typed.ProductReturns): a walker into which callback specialization copied its callback (`$typed.mono...`) gets a return twin with the same captures, and a site hands the twin the captures it handed the entry; 281: local packs made on typed Core (Core.Typed.LocalProducts.localPacksClosed, the last link stage; the erased LocalPacks pass is gone): a let or pattern binding whose value is a cheap tree of tests ending in one tuple or record of two to eight fields, or in an update of a record planned over one layout, read only by field, keeps the tree and answers its fields in registers from the typed lowering; the copies take a tree after pattern bindings in front; the erased pool-reset analysis does not count a pack as a call (Reuse.Analysis.poolResetters); 280: product twins of join points (Core.Typed.ProductReturns): a result that comes through a join point answers in registers, the twin jumping to the join point's twin; a call fits an entry when a row variable stands for a record's extra fields (Type.Relation.instanceOf), for return twins, field workers and variant twins; the erased reuse pass leaves return twins alone (Reuse.hs); 279: product-return sites through `case` (Core.Typed.ProductReturns): a call whose answer a `case` takes apart, or a record read only by its fields, calls the twin; a call of a return twin is the function's own call for owned-map walkers (Reuse.ListSpine) and tick batching (Codegen.Placement); 278: variant returns made on typed Core (Core.Typed.VariantReturns, the last link stage; the erased Core.Opt.VariantReturns is gone): a twin and every function that calls one are emitted from the typed lowering; a site may follow entry ticks; 277: an update of a record written in place builds one record (Core.Typed.LocalProducts); 276: the erased scalar workers and local products are gone; tuples, records and constructors built only to be taken apart are taken apart on typed Core (Core.Typed.LocalProducts, before TRMC); typed product returns cover loops without a planned loop region; 275: consuming workers made on typed Core (Core.Typed.Reuse.Plan; a fresh local handed to a definition that rebuilds its parameter calls the definition's private worker); typed reuse of an update over an open row with one layout; cheap local products are left to the erased optimizer only when every use reads a field; 274: constructor reuse made on typed Core after product returns (Core.Typed.ReuseCell; a product built from the fields of a local that holds a cell of its own is written over it; cheap local products the erased optimizer scalarizes are left alone); 273: region placement planned in the link pipeline before product returns (call regions in the checked code, loop regions settled from the plan at emission); a call under a region is never a twin site; 272: product-return twins of non-loop functions made on typed Core (Core.Typed.ProductReturns), across the image; an imported twin answers in registers; 271: field workers made on typed Core (Core.Typed.FieldWorkers), across the image; the erased field-worker pass is gone; 270: known calls resolved before erasure (closures, partial applications, function names; the erased specializer and erased vector fusion are gone); 268: big-integer literals as static objects (OBigInt), right shift by a literal as one arithmetic shift (OSarImm), F64.toInt answers an Option; 267: exact shifts and literals of any size; 266: String lengths as facts (one value per String, dead length fragments dropped); 265: assumptions read as range facts; bounded exact Int operations on raw words (264: small literal + - * folded in the IR)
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
    tgtPairReturns :: Bool, -- Core.Opt.PairReturns: a pair answered in two registers
    tgtPipelineInline :: Bool,
    tgtReuse :: Bool,
    -- every function that may reset the pool, over the whole linked program
    -- (Reuse.poolResetters): constructor reuse never spans a call to one
    tgtPoolResetters :: S.Set String, tgtSpineBuilders :: M.Map String (Int,Int),
    -- std/map's balance and node bodies from the linked program (owned maps;
    -- named by module hash, so a changed std/map changes the unit's Core)
    tgtMapBodies :: M.Map String ([String], Core),
    tgtTypedIr :: Maybe String, -- optional lowering report; does not change emitted code
    tgtTypedCompare :: Bool, -- lower every S1 function both ways and compare (FPR_TYPED_LOWER_CHECK=1)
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

    emStackFrames :: ![Stack.Frame], -- structured authority for callback admission
    emScalarFallbacks :: [(String, String)], -- scalar selection refusals, before kernel diagnostics
    emRefusals :: [(String, String)], -- functions and kernels it did not emit natively, with reasons
    emData :: [String], -- static objects in the selected target syntax
    -- P2 typed lowering, slice 2 count (lazy; read only by
    -- FPR_TYPED_LOWER_STAGES): the program after Core optimization, the
    -- bodies handed to lowering, and the native functions lowered from them
    emOptimized :: Prog,
    emEligible :: Prog,
    emLowered :: M.Map String Fn,
    emTypedUse :: TypedUse
  }

-- P2 typed lowering, slice 2: what emission did with each typed S1 function
-- it was given. `tuTyped` were emitted from the typed lowering (its plan is
-- the Core handed to lowering, or the erased lowering of the function gave
-- the same native function); the others kept the erased
-- function: the optimizer made them a wrapper around a worker or reused a
-- cell in them, region placement
-- rewrote them, the ARC normalization applies, or the erased lowering
-- refused. `tuDisagree` (name, erased, typed) is a compiler error.
data TypedUse = TypedUse
  { tuTyped :: [String],
    tuDirect :: [String], -- of tuTyped: emitted without lowering the erased Core
    -- of tuTyped: variant twins and the functions that call one, which only
    -- the typed lowering can write (Core.Typed.VariantReturns): never
    -- compared, not even by FPR_TYPED_LOWER_CHECK=1
    tuVariant :: [String],
    tuWorker :: [String],
    tuReuse :: [String],
    tuOptimized :: [String],
    tuPlaced :: [String],
    tuArc :: [String],
    tuAbsent :: [String],
    tuDisagree :: [(String, Fn, Fn)] }

rv64, rv32 :: Target
rv64 = Target {tgtW=8,tgtName="rv64",tgtFuel=True,tgtArc=False,tgtWeak=False,tgtHeapProof=False,tgtStackReport=False,
  tgtSimd=False,tgtFusion=True,tgtFloatInline=True,tgtScalarFast=True,tgtIndexedMemory=True,
  tgtPairReturns=True,tgtPipelineInline=True,tgtReuse=True,tgtSpineBuilders=M.empty,tgtMapBodies=M.empty,tgtPoolResetters=S.singleton "Sys.poolReset",
  tgtTypedIr=Nothing,tgtTypedCompare=False,tgtHal=M.empty,tgtPolicy=m2Policy,
  tgtNative=Just (defaultMode (DirectRV (policyWidth m2Policy) RV.HartTp))}
rv32 = rv64 {tgtW=4,tgtName="rv32",tgtFloatInline=False,
  tgtPolicy=m2Policy {polProfile=Rv32},
  tgtNative=Just (defaultMode (DirectRV (policyWidth (m2Policy {polProfile=Rv32})) RV.HartTp))}

defaultMode :: NativeBackend -> NativeMode
defaultMode backend = NativeMode PerFunction StrictAll "native" (Just backend) False noTune False True False False

-- The typed-IR lowering of M1 (docs/2026-10-20-TYPED-NATIVE-IR-PLAN.md), as a
-- diagnostic report: which functions lower, why the others
-- do not, their dumps (`dump`) and the reference evaluator's answer for
-- `eval:<fn>:<int>...`.  A verifier failure is a compiler error, never a
-- fallback.  Nothing here changes what is emitted.
typedIrNotes :: Maybe String -> Policy -> ScalarSignatures -> M.Map String Int -> M.Map String Prim -> Prog -> Prog -> [String]
typedIrNotes Nothing _ _ _ _ _ _ = []
typedIrNotes (Just mode) policy sigs ext hal prog emitted =
  case verifyProgramWidth (policyWidth policy) lowered >> verifyProgramWidth (policyWidth policy) simplified of
    Left err -> error ("typed-ir: " ++ err)
    Right () ->
      ["typed-ir: coverage " ++ show (M.size simplified) ++ "/" ++ show (M.size emitted) ++ " functions"]
        ++ ["typed-ir: " ++ n ++ " lowered (" ++ show (length (fnBlocks f)) ++ " blocks, " ++ show (sum (map (length . bInstrs) (fnBlocks f))) ++ " instructions"
              ++ maybe "" (\k -> ", " ++ show k ++ " removed by simplification") (M.lookup n removed) ++ ")" | (n, f) <- M.toList simplified]
        ++ ["typed-ir: " ++ n ++ " fallback: " ++ r | (n, r) <- failures]
        ++ (if "dump" `elem` ws then concatMap (map ("typed-ir: | " ++) . lines . dumpFn) (M.elems simplified) else [])
        ++ (if "dumplowered" `elem` ws then concatMap (map ("typed-ir: lowered | " ++) . lines . dumpFn) (M.elems lowered) else [])
        ++ concatMap evalNote ws
  where
    (lowered0, failures) = lowerProgram policy sigs prog emitted ext hal
    lowered = inlineFor policy lowered0
    -- the simplified program is what the backend consumes; the lowered one
    -- is kept beside it as the differential oracle of every evaluation
    (simplified, removed) = either (\e -> error ("typed-ir: " ++ e)) id (Simplify.simplifyProgramWith (Simplify.policyOptions policy) lowered)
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
-- constructor reuse, and the normalization run with it (Core.Opt.Pipeline:
-- NormalizeForReuse needs both): the typed lowering's plan substitutes Int
-- literal lets exactly when normIn runs (normalizesLiterals)
reuses :: Target -> Bool
reuses tgt = tgtReuse tgt && tgtW tgt == 8 && tgtFuel tgt && not (tgtArc tgt)

normalizesLiterals :: Target -> Bool
normalizesLiterals tgt = reuses tgt && tgtScalarFast tgt

-- the erased optimizer's rewrites the typed plan is given on this target
planRewrites :: Target -> Rewrites
planRewrites tgt = Rewrites {rewriteLets = normalizesLiterals tgt, rewriteStrings = reuses tgt, rewriteKernels = Nothing}

-- A typed function lowered again with other plan rewrites and primitives
-- (Compiler.Native.TypedLowering.loweredAgain): its native function and the
-- Core its plan then stands for.
type Relower = Rewrites -> M.Map String Prim -> Either String (Fn, ([String], Core))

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
emitNative :: Target -> NativeMode -> SymbolPolicy -> NativeBackend -> Fn -> Either String NativeFn
emitNative tgt nm symbols backend = case backend of
  DirectA64 fmt hart -> emitFnA64WithSymbols symbols (A64Config fmt hart (tgtPolicy tgt) exps (tgtWeak tgt) (nmSelfLoops nm) (nmForwardParams nm) (nmFramelessEntry nm) (nmTune nm))
  DirectQX64 -> X64.emitFnX64WithSymbols symbols (X64.X64Config (tgtPolicy tgt) exps (tgtWeak tgt) (nmSelfLoops nm) (nmForwardParams nm) (nmTune nm) X64.HartBorrow False)
  DirectRV width hart -> RV.emitFnRVWithSymbols symbols (RV.RVConfig width (tgtPolicy tgt) hart exps (tgtWeak tgt) (nmSelfLoops nm))
  DirectX64 fmt -> X64.emitFnX64WithSymbols symbols (X64.X64Config (tgtPolicy tgt) exps (tgtWeak tgt) (nmSelfLoops nm) (nmForwardParams nm) (x64Tune nm) (if fmt == MachO then X64.HartTlvMachO else X64.HartTls) (nmX64Ra nm))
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

nativeSelect :: M.Map String (Fn, ([String], Core)) -> M.Map String Relower -> (S.Set String,S.Set String) -> Prog -> S.Set String -> Prog -> Target -> Bool -> NativeMode -> CheckedKinds -> ScalarSignatures -> M.Map String Int -> SymbolPolicy -> Prog -> Prog -> ([(String, SpecPlan)], M.Map String NativeFn, [(String, String)], [String], [Heap.Equation], Prog, M.Map String Fn, TypedUse)
nativeSelect typed0 again (early,late) input placed reference tgt spec nm vkinds sigs ext exps prog emitted =
  (\(a,b,c,d,e) -> (a,b,c,d,e,eligible,lowered0,typedUse)) $ case verifyProgramWidth (policyWidth (tgtPolicy tgt)) lowered0 >> verifyProgramWidth (policyWidth (tgtPolicy tgt)) lowered of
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
            resultsWith pick = [(n, emitNative (pick n) nm exps backend f) | (n, f) <- M.toList lowered]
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
            nativeNote nf = "typed-ir-backend: " ++ nfName nf ++ " native (frame " ++ frameOf nf ++ ", native-insns-v1 segmax=" ++ bound (rSegMax (nfReport nf)) ++ " exittail=" ++ bound (rExitTail (nfReport nf)) ++ " ccalls=" ++ show (rCCalls (nfReport nf)) ++ ")"
            -- the header's layout and allocation facts: `frame=N saved=... values=... spills=...` (M3)
            frameOf nf = case nfLines nf of
              (hdr : _) -> case dropWhile (not . isPrefixOf "frame=") (words hdr) of (f : rest) -> unwords (drop 6 f : rest); [] -> "?"
              [] -> "?"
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
    -- P2 typed lowering, authoritative (docs/2026-12-01-TYPED-LOWERING-AUTHORITATIVE.md):
    -- an S1 function whose plan stands for the Core the optimizer left is
    -- emitted from its typed lowering, and the erased lowering of it is not
    -- run. Every other function is lowered from its erased Core as before.
    -- `tgtTypedCompare` (FPR_TYPED_LOWER_CHECK=1) lowers every function both
    -- ways and makes a difference a compiler error: the assertion the
    -- typed-lowering check and the unit tests run.
    lowerErased defs = lowerProgram (tgtPolicy tgt) sigs lookupProg defs ext (M.union kernelPrims (foreignEntries tgt))
    authoritative = (if tgtTypedCompare tgt || tgtArc tgt then S.empty else M.keysSet (M.filterWithKey standing typed)) `S.union` variantFns
    -- Variant returns are made on typed Core (Core.Typed.VariantReturns) and
    -- written only by the typed lowering: a twin's erased body still builds
    -- its constructors, and a site's erased body reads a cell. A twin, or a
    -- function that calls one, is emitted from its typed lowering, and has
    -- to have one.
    variantFns = M.keysSet (M.filterWithKey (\n (_, b) -> isVariantTwin n || any isVariantTwin (freeVars b)) eligible)
    variantMissing = [n | n <- S.toList variantFns, M.notMember n typed]
    -- The plan stands for the function unless something gave it another
    -- shape after erasure: region placement, an optimizer pass that is not
    -- one of the plan's own two rewrites, or a vector kernel site. The
    -- plan's Core is not built for this. A function no pass touched needs
    -- no comparison at all; one the passes before normalization touched
    -- (`early`) stands when the optimizer's result is still what the plan's
    -- two rewrites make of the optimizer's input. The comparison with the
    -- plan itself is the checking mode's (`tgtTypedCompare`), below.
    -- A function with vector kernel sites stands when its plan, lowered
    -- again with the sites (kernelTyped), stands for the Core with them.
    standing n _ = S.notMember n placed && S.notMember n late
      && maybe False (\(_, ks) -> null ks || M.member n kernelTyped) (M.lookup n rewritten)
      && maybe False (\body -> fmap fst (M.lookup n rewritten) == Just body
           && (S.notMember n early || fmap (rewriteErased (planRewrites tgt)) (M.lookup n input) == Just body)) (M.lookup n eligible)
    -- Vector kernel sites on the typed plan (Codegen.LowerTyped.kernelPlan):
    -- a function with sites is lowered again, its plan given the sites this
    -- emission makes, from the same decisions (kernelOracle), so that it
    -- calls the same kernels.
    kernelTyped = M.fromList
      [ (n, relowered)
      | (n, (_, _ : _)) <- M.toList rewritten, M.member n typed0, Just relower <- [M.lookup n again],
        Right relowered <- [relower (planRewrites tgt) {rewriteKernels = Just kernelOracle} (M.union kernelPrims (foreignEntries tgt))] ]
    typed = M.union kernelTyped typed0
    kernelOracle bound e = case vecSpec (tgtFusion tgt) vkinds prog (`S.member` bound) e of
      Just (plan, args) | (tgtW tgt == 8 && tgtFloatInline tgt) || not (specUsesFloat prog plan) -> Just (specSymbol plan, args)
      _ -> Nothing
    (erased0, loweringFailures)
      | not (null variantMissing) = error ("typed-ir: variant returns without a typed lowering: " ++ intercalate ", " variantMissing)
      | otherwise = lowerErased (M.withoutKeys eligible authoritative)
    decisions = M.mapWithKey decide typed
    decide n (t, planned)
      | S.member n authoritative = Right t
      | otherwise = case M.lookup n erased0 of
          Nothing -> Left (Left "absent")
          Just e
            | tgtArc tgt -> Left (Left "arc")
            | e {fnSourceParams = []} == t {fnSourceParams = []} -> Right t
            -- the optimizer made it a wrapper around a worker (scalar, field,
            -- return, storage or consume workers: every one is a `$worker.` name)
            | Just (_, b) <- M.lookup n eligible, any ("$worker." `isPrefixOf`) (freeVars b) -> Left (Left "worker")
            -- constructor reuse (Reuse.hs) wrote a fresh cell over a uniquely
            -- owned one (`$reuse.fresh`): P4 plans it on typed facts
            | Just (_, b) <- M.lookup n eligible, any ("$reuse." `isPrefixOf`) (freeVars b) -> Left (Left "reuse")
            | S.member n placed -> Left (Left "placed")
            -- outside the checking mode the plan's Core is never built: a
            -- function that reaches here was reshaped
            | not (tgtTypedCompare tgt) -> Left (Left "optimized")
            -- the plan stands for other Core than erasure gave this function:
            -- a planning disagreement
            | Just source <- M.lookup n reference, boundaryOf n source /= comparable planned -> Left (Right (e, t))
            -- the optimizer reshaped the body (let sinking, inlining, ...): the
            -- Core lowered is not the Core erasure and the plan agree on. The
            -- typed optimizer is a separate P2 slice.
            | Just lowered <- M.lookup n eligible, comparable lowered /= comparable planned -> Left (Left "optimized")
            -- the same Core lowered two ways: a lowering disagreement
            | otherwise -> Left (Right (e, t))
    comparable (ps, b) = canonical (ps, substituteLiterals b)
    -- the boundary erasure as the plan sees it: where the optimizer's
    -- normalization runs, the plan has had the same let rewrites
    -- (Codegen.LowerTyped.normalizePlan)
    boundary = comparable . rewriteErased (planRewrites tgt)
    -- with the kernel sites, where the plan was given them
    boundaryOf n source
      | M.member n kernelTyped = let (ps, b) = rewriteErased (planRewrites tgt) source in comparable (ps, fst (kernelSites (S.fromList ps) b))
      | otherwise = boundary source
    lowered0 = M.union (M.mapMaybe (either (const Nothing) Just) decisions) erased0
    typedUse = TypedUse
      { tuTyped = [n | (n, Right _) <- M.toList decisions],
        tuDirect = S.toAscList (authoritative `S.difference` variantFns),
        tuVariant = S.toAscList variantFns,
        tuWorker = kept "worker", tuReuse = kept "reuse", tuOptimized = kept "optimized", tuPlaced = kept "placed", tuArc = kept "arc", tuAbsent = kept "absent",
        tuDisagree = [(n, e, t) | (n, Left (Right (e, t))) <- M.toList decisions] }
    kept why = [n | (n, Left (Left w)) <- M.toList decisions, w == why]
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
    rewritten = if spec then M.map (\(ps, b) -> let (b', ks) = kernelSites (S.fromList ps) b in ((ps, b'), ks)) emitted else M.map (\d -> (d, [])) emitted
    eligible = M.map prepare (M.map fst rewritten)
    prepare def@(ps,b)
      | tgtArc tgt = normalizedArc def
      | otherwise = (ps, if tgtIndexedMemory tgt && not (tgtFuel tgt || tgtArc tgt)
          then indexedMemory (M.keysSet prog `S.union` M.keysSet ext) (S.fromList ps) b else b)
    failures = loweringFailures
    kernelPrims = M.fromList [(kernelName sym, Prim (length args) (Just sym) Nothing) | (_, ks) <- M.elems rewritten, (sym, _, args) <- ks]
    kernelsOf accepted = M.toList (M.fromList [(sym, plan) | (n, (_, ks)) <- M.toList rewritten, M.member n accepted, (sym, plan, _) <- ks])
    kernelName sym = "$vkernel:" ++ sym
    -- every site, innermost arguments first, in source evaluation order
    kernelSites bound e
      | Just (plan, args) <- vecSpec (tgtFusion tgt) vkinds prog (`S.member` bound) e,
        (tgtW tgt == 8 && tgtFloatInline tgt) || not (specUsesFloat prog plan) =
          let sym = specSymbol plan
              (args', ks) = unzip (map (kernelSites bound) args)
           in (foldl CApp (CVar (kernelName sym)) args', concat ks ++ [(sym, plan, args')])
      | otherwise = case e of
          CApp a b -> let (a', ka) = kernelSites bound a; (b', kb) = kernelSites bound b in (CApp a' b', ka ++ kb)
          CLet x a b -> let (a', ka) = kernelSites bound a; (b', kb) = kernelSites (S.insert x bound) b in (CLet x a' b', ka ++ kb)
          CIf c t f -> let (c', kc) = kernelSites bound c; (t', kt) = kernelSites bound t; (f', kf) = kernelSites bound f in (CIf c' t' f', kc ++ kt ++ kf)
          CMk t v fs -> let (fs', ks) = unzip (map (kernelSites bound) fs) in (CMk t v fs', concat ks)
          CTagEq t v x -> let (x', k) = kernelSites bound x in (CTagEq t v x', k)
          CProj i x -> let (x', k) = kernelSites bound x in (CProj i x', k)
          CLam ps b -> let (b', k) = kernelSites (S.union bound (S.fromList ps)) b in (CLam ps b', k)
          _ -> (e, [])
    -- the simplification passes (Codegen.Simplify), each verified; a
    -- failure is a compiler error
    lowered1 = either (\e -> error ("typed-ir: " ++ e)) fst (Simplify.simplifyProgramWith (Simplify.policyOptions (tgtPolicy tgt)) (inlineFor (tgtPolicy tgt) lowered0))
    -- FPR_TYPED_IR_SPLIT_ENTRY: verified like the simplification (a refusal is a compiler error)
    lowered
      | x64Frames nm = M.map (splitEntryValuesWith (\op -> callLike op && not (preservedOnX64 op))) lowered1
      | nmSplitEntry nm = M.map splitEntryValues lowered1
      | otherwise = lowered1

-- Calls inside loops become the callee's blocks (Codegen.InlineCalls) where
-- the hosted profiles run: before simplification, so the views, bounds and
-- invariants of the merged loop are found by the passes that follow.
inlineFor :: Policy -> M.Map String Fn -> M.Map String Fn
inlineFor policy program
  | polProfile policy `elem` [HostedBase, QosApp] && policyWidth policy == W64 = inlineCalls program
  | otherwise = program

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
emitProductProgramWithImports = emitTypedProductProgramWithImports M.empty M.empty S.empty M.empty

-- `typed`: typed native functions to emit in place of the erased lowering's
-- where the two agree, each with the Core its plan stands for; `again`: each
-- of them lowered again with other rewrites (vector kernel sites); `placed`:
-- the names region placement rewrote; `reference`: the unit's Core before
-- the emission's optimization (placement's result)
emitTypedProductProgramWithImports :: M.Map String (Fn, ([String], Core)) -> M.Map String Relower -> S.Set String -> Prog -> ProductParameters -> S.Set String -> Prog -> Target -> Bool -> Bool -> [ModExport] -> M.Map String Int -> SymbolPolicy -> S.Set String -> Prog -> Emission
emitTypedProductProgramWithImports typed again placed reference products checked imports tgt rvv spec exports ext symbols elide prog0 =
  let opts = OptimizationOptions
        { optPairReturns = tgtPairReturns tgt && tgtW tgt == 8 && not (tgtArc tgt) && polProfile (tgtPolicy tgt) == HostedBase && productBackendWidth (tgtNative tgt >>= nmBackend) >= 2,
          optProductWidth = productBackendWidth (tgtNative tgt >>= nmBackend),
          optNormalize = tgtScalarFast tgt,
          optReuse = reuses tgt,
          optPoolResetters = tgtPoolResetters tgt, optSpineBuilders = tgtSpineBuilders tgt, optMapBodies = tgtMapBodies tgt }
      -- Variant twins and the functions that call them (Core.Typed
      -- .VariantReturns) are written only by the typed lowering. The erased
      -- optimizer reads them, as imports, and changes or copies none of them:
      -- a worker or twin it made from one would be lowered from erased Core
      -- that reads a cell where the typed code answers words.
      variantUsers = M.filterWithKey (\n (_, b) -> isVariantTwin n || any isVariantTwin (freeVars b)) prog0
      optimized = either (error . ("Core optimization: " ++)) id
        (optimizeCoreWithImports (imports `M.union` variantUsers) opts elide (M.withoutKeys prog0 (M.keysSet variantUsers)))
      prog = optimizedProgram optimized `M.union` variantUsers
      workerSigs = optimizedSignatures optimized
      emitted = M.withoutKeys prog elide
      nm = fromMaybe (error "typed-ir: no native backend selected") (tgtNative tgt)
      context=prog `M.union` imports
      -- checked callback kinds for the vector planner (P2 bridge slice 5)
      vkinds=checkedKinds context products
      (requests,nativeFns,failures,notes,heapFacts,eligibleBodies,loweredFns,typedUse) = nativeSelect typed again (optimizationReshaped optimized) prog0 placed reference tgt spec nm vkinds workerSigs ext symbols context emitted
      (kernels,kernelFailures,kernelNotes) = emitSpecs tgt rvv ext symbols context requests
      allFns = M.elems nativeFns ++ kernels
      strings = M.elems (M.fromList [(stringLabel str,str) | nf <- allFns,str <- nfStrings nf])
      floats = S.toList (S.fromList (concatMap nfBoxedFloats allFns))
      bigInts = S.toList (S.fromList (concatMap nfBigInts allFns))
      format = case nmBackend nm of Just (DirectA64 fmt _) -> fmt; Just (DirectX64 fmt) -> fmt; _ -> ELF
      stackBounds = Stack.analyse (map nfStack allFns)
      stackLines = if not (tgtStackReport tgt) then [] else [Stack.reportLine f b | nf <- allFns, let f = nfStack nf,
                    Just b <- [M.lookup (Stack.frameSymbol f) stackBounds]]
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
      { emNotes = optimizationNotes optimized ++ concat [declines tgt spec vkinds prog fn b | (fn,(_,b)) <- M.toList emitted]
          ++ kernelNotes ++ typedIrNotes (tgtTypedIr tgt) (tgtPolicy tgt) workerSigs ext (foreignEntries tgt) prog emitted ++ notes,
        emNative = nativeText,
        emNativeNames = M.keys nativeFns,
        emHeapEquations = if tgtHeapProof tgt then heapFacts else [],
        emStackFrames = if tgtStackReport tgt then map nfStack allFns else [],
        emScalarFallbacks = failures,
        emRefusals = failures ++ kernelFailures,
        emData = dat,
        emOptimized = prog,
        emEligible = eligibleBodies,
        emLowered = loweredFns,
        emTypedUse = typedUse }

declines :: Target -> Bool -> CheckedKinds -> Prog -> String -> Core -> [String]
declines tgt spec vkinds prog owner = goD S.empty
  where
    goD bound e =
      here ++ case e of
        CApp a b -> goD bound a ++ goD bound b
        CLet x a b -> goD bound a ++ goD (S.insert x bound) b
        CIf c t f -> concatMap (goD bound) [c, t, f]
        CMk _ _ fs -> concatMap (goD bound) fs
        CTagEq _ _ x -> goD bound x
        CProj _ x -> goD bound x
        CLam ps b -> goD (foldr S.insert bound ps) b
        _ -> []
      where
        here = case spineOf e of
          (CVar op, args)
            | Just n <- lookup op [("Vec.map", 2), ("Vec.mapAs", 3), ("Vec.filter", 2), ("Vec.fold", 3)],
              length args == n, -- FULL spines only: a partial spine is
              -- just the inside of the real call, not a site
              fe : _ <- (if op == "Vec.mapAs" then drop 1 args else args),
              (CVar f, caps) <- spineOf fe,
              M.member f prog,
              not (S.member f bound) ->
                case vecSpec (tgtFusion tgt) vkinds prog (`S.member` bound) e of
                  Nothing ->
                    [ "vec note: " ++ op ++ " over `" ++ f ++ "`" ++ capsNote caps ++ " (in " ++ owner
                        ++ ") runs in the GENERIC apply tier -- " ++ why op f caps
                    ]
                  Just (plan,_)
                    | (tgtW tgt /= 8 || not (tgtFloatInline tgt)), specUsesFloat prog plan ->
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


-- a kernel's symbol: one per (op, element function), as requestSpec names it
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

-- Reuse the planner's column duals as ordinary Core functions, so callback
-- lowering, checked arithmetic, allocation and target selection stay shared.
typedRecordPlan :: Target -> Prog -> String -> SpecPlan -> Either String (K.RecordKernel, Prog)
typedRecordPlan tgt prog sym p
  | Just mp <- spMv p, Just sigs <- mvKinds mp = do
      let kinds = concat [out:ks | (ks,out) <- sigs]
      unless (all (`elem` [KI,KD,KS]) kinds) (Left "typed record map supports Int/F64/F32 fields")
      when (tgtW tgt == 4 && any (`elem` kinds) [KD,KS]) (Left "RV32 float record columns use boxed values")
      let fields = [(dual ++ "_" ++ show i,ms,cs,body) | (i,((ms,cs),body)) <- zip [0::Int ..] (mvFields mp)]
          defs = M.fromList [(f,body) | (f,_,_,body) <- fields]
          hasCap = maybe False ((==2) . length . fst) (M.lookup (spFn p) prog)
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
                 M.singleton dual (ps,b))
  | otherwise = Left ("typed " ++ operationKey (spOp p) ++ " record/SIMD kernel not implemented")
  where dual = "$record:" ++ sym

emitSpecs :: Target -> Bool -> M.Map String Int -> SymbolPolicy -> Prog -> [(String,SpecPlan)] -> ([NativeFn],[(String,String)],[String])
emitSpecs tgt rvv ext exps prog requested =
  let native pair@(sym,p) = case tgtNative tgt of
        Just nm | Just backend <- nmBackend nm -> do
          (builder, extra, roots) <- case spOp p of
           LayoutMap layout -> pure (const (K.lowerMapAsKernel (tgtPolicy tgt) (K.MapAsKernel sym (spFn p) (spCaps p) layout)), M.empty, [])
           _ -> if isJust (spSoa p) || isJust (spMv p)
            then do
              (kernel,defs) <- typedRecordPlan tgt prog sym p
              pure (\callbacks -> K.lowerRecordKernel (tgtPolicy tgt) callbacks kernel, defs, M.keys defs)
            else do
              kernel0 <- typedKernelPlan sym p
              let kernel = kernel0 {K.kernelSimd = simdPlan tgt prog p,
                                    K.kernelRvvSum = rvv && spRvv p == Just RvvFoldSum && spScalar p && spCaps p == 0}
              pure (\callbacks -> K.lowerKernel (tgtPolicy tgt)
                      (if isJust (pipelineOf p) && not (tgtPipelineInline tgt) then M.empty else callbacks) kernel,
                    M.empty, [f | K.Stage _ f _ <- K.kernelStages kernel])
          let names = S.toList (spClosure p) ++ roots
              available = M.union extra prog
              chosen = M.filterWithKey (\n _ -> n `elem` names) available
              (loweredCallbacks, failures) = lowerProgram (tgtPolicy tgt) M.empty available chosen ext (foreignEntries tgt)
              callbacks = K.kernelCallbacks loweredCallbacks
          when (not (null failures)) (Left ("callback lowering: " ++ show failures))
          fn <- builder callbacks
          -- These implementations are only called inside this artifact.
          -- Different units may specialize the same home callback; exporting
          -- their kernel copies would collide without representing PAP values.
          nfs <- mapM (\f -> emitNative tgt nm exps backend f) (fn : M.elems callbacks)
          if polFuel (tgtPolicy tgt) && any ((== Nothing) . rSegMax . nfReport) nfs
            then Left "native-insns-v1 is UNBOUNDED"
            else Right nfs
        _ -> Left "typed backend unavailable"
      results = [(pair,native pair) | pair <- requested]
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

isGpuPairSum :: SpecPlan -> Bool
isGpuPairSum p = case spSoa p of
  Just ([0, 1], [acc, c0, c1], body, _) ->
    sort (addTerms (strip body)) == sort [acc, c0, c1]
  _ -> False
  where
    strip (CLet x a b) = substGpu x (strip a) (strip b)
    strip (CIf (CMk 1 1 []) t _) = strip t
    -- A field read inlined into the sum keeps its always-true shape guard
    -- as an operand, not as a let above the sum; see through it there too.
    strip (CApp f a) = CApp (strip f) (strip a)
    strip e = e
    addTerms (CApp (CApp (CVar "+") a) b) = addTerms a ++ addTerms b
    addTerms (CVar x) = [x]
    addTerms _ = ["<not-add>"]
    substGpu x a = go
      where
        go (CVar y) | y == x = a
        go (CApp f y) = CApp (go f) (go y)
        go (CLet y v b) | y /= x = CLet y (go v) (go b)
        go (CIf c t e) = CIf (go c) (go t) (go e)
        go e = e
