-- Intent: Cross-unit typed Core optimization pipeline (`linkAndOptimize`).
-- Orders list fusion, callback specialization and Base inlining rounds,
-- known-constructor/vector-read/normalization/local-product/TRMC/field-worker
-- passes, owned maps and lists, region placement, register returns, reuse,
-- and local packs so each stage sees the invariants left by earlier stages.
-- Private code that a stage has left without a caller is dropped between them.
module Compiler.Compile.Link (linkAndOptimize) where

import qualified Codegen as Backend (tgtW)
import Codegen.Policy (Policy (..), Profile (..))
import Compiler.CommandLine (CompileArguments (..), usesRawAbi)
import qualified Compiler.Native.Linked as Linked
import qualified Compiler.Options as Options
import Core.Typed.Callback (CallbackMode)
import Core.Typed.Fusion (FusionNote)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Diagnostic.Remark as Remark

linkAndOptimize ::
  CompileArguments ->
  Options.CodegenOptions ->
  Policy ->
  Remark.Mode ->
  CallbackMode ->
  -- the widest product the target answers in registers (0: none), and
  -- the functions of a region plan's loops
  (Int, plan -> S.Set String) ->
  -- region placement: its plan, and the program with the plan's call regions
  (Linked.LinkedProgram -> Either String (Linked.LinkedProgram, plan)) ->
  -- constructor reuse on the checked code: the functions of the plan's
  -- loops, where the target has reuse
  -- and the widths whose cheap local products the erased optimizer keeps
  -- in registers
  Maybe (plan -> S.Set String, Int -> Bool) ->
  [Either String Linked.NativeArtifact] ->
  Either String (Linked.LinkedProgram, plan, [FusionNote], [String])
linkAndOptimize opts codegen irPolicy remarkMode callbackMode (productWidth, loopMembers) regions reuse artifactResults = do
  base <- sequence artifactResults >>= Linked.linkArtifacts
  (listed, listNotes) <-
    if usesRawAbi opts || oBuiltin opts || not (Options.cgListFuse codegen)
      then pure (base, [])
      else checkedStage "checked list fusion" (Linked.fuseListLinkedWithHelpers (remarkMode /= Remark.Off) (not (oNoInline opts)) base)
  let caseKnownOn = Options.cgCaseKnown codegen && not ((usesRawAbi opts || oBuiltin opts) && not (Options.cgTypeSpec codegen))
      simplifyCases label program
        | caseKnownOn = checkedStage label (Linked.caseKnownLinked program)
        | otherwise = pure program
      resolveCalls label program
        | Options.cgSpecialize codegen && Options.cgKnownCalls codegen && not (usesRawAbi opts) =
            checkedStage label (Linked.resolveKnownLinked program)
        | otherwise = pure program
  original <- checkedStage "callback specialization before inlining" (Linked.specializeLinkedWithDecisions (remarkMode /= Remark.Off) callbackMode listed)
  (inlined, lookups) <-
    if usesRawAbi opts || oNoInline opts
      then (\q -> (q, 0 :: Int)) <$> simplifyCases "checked case of known constructor" original
      else do
        -- Split the three initial rounds. Even if specialization creates
        -- no new symbol, resolving a partial call can expose a new callee.
        inlined1 <- checkedStage "checked Base inlining" (Linked.inlineLinkedWithDecisions (remarkMode /= Remark.Off) 2 24 64 original)
        -- std/sortedmap lookups by a known comparator (Core.Typed.MapLookups):
        -- on the inlined code, where a lookup's comparator has its type at
        -- the call; the specialization below clones the walkers with it.
        -- Where the target has reuse, as the erased pass's were;
        -- FPR_NO_MAP_LOOKUPS=1 switches it off.
        (looked, looks) <- case reuse of
          Just _ | Options.cgMapLookups codegen -> checkedStage "checked map lookups" (Linked.mapLookupsLinked inlined1)
          _ -> pure (inlined1, 0)
        -- Reveal inlined constructor-bound callbacks before resolving calls.
        cells <- simplifyCases "known constructors before callbacks" looked
        exposed <- resolveCalls "resolve partial applications before callbacks" cells
        specialized2 <- checkedStage "callback specialization after inlining" (Linked.specializeLinkedWithDecisions (remarkMode /= Remark.Off) callbackMode exposed)
        inlined2 <- checkedStage "checked Base inlining after specialization" (Linked.inlineLinkedWithDecisions (remarkMode /= Remark.Off) 1 24 64 specialized2)
        -- A newly direct launch may now have exposed an App pattern.
        unpacked <- simplifyCases "known constructors after callback inlining" inlined2
        specialized3 <- checkedStage "callback specialization round 3" (Linked.specializeLinkedWithDecisions (remarkMode /= Remark.Off) callbackMode unpacked)
        if M.size (Linked.linkedSymbols specialized3) == M.size (Linked.linkedSymbols unpacked)
          then pure (specialized3, looks)
          else do
            inlined3 <- checkedStage "checked Base inlining round 3" (Linked.inlineLinkedWithDecisions (remarkMode /= Remark.Off) 1 24 64 specialized3)
            (\q -> (q, looks)) <$> simplifyCases "checked case of known constructor" inlined3
  -- All callbacks have the copies they get. What a copy was made from, or an earlier
  -- copy, is often called by nobody now: no pass below has to work on it.
  (specialized, unusedFirst) <- unused S.empty inlined
  vectors <-
    if usesRawAbi opts || not (Options.cgVecPeek codegen)
      then pure specialized
      else checkedStage "checked vector reads" (Linked.planVectorReadsLinked specialized)
  normalized <-
    if usesRawAbi opts || oBuiltin opts || Backend.tgtW (oTarget opts) /= 8 || not (Options.cgReuse codegen)
      then pure vectors
      else checkedStage "checked Base normalization" (Linked.normalizeLinked vectors)
  knownAfterNorm <-
    if not caseKnownOn
      then pure normalized
      else checkedStage "checked case of known constructor after normalization" (Linked.caseKnownLinked normalized)
  (fused, notes) <-
    if usesRawAbi opts || not (Options.cgFusion codegen)
      then pure (knownAfterNorm, listNotes)
      else do
        (fused, vecNotes) <- checkedStage "checked vector fusion" (Linked.fuseLinked knownAfterNorm)
        pure (fused, listNotes ++ vecNotes)
  -- calls of a closure the optimizer has brought next to its call
  resolved <- resolveCalls "checked known closure calls" fused
  -- A tuple or record built only to be taken apart is kept in locals, one
  -- per field (Core.Typed.LocalProducts); where the target has reuse, as
  -- the erased optimizer's local products were. Cheap trees are copied per
  -- field at the widths the local packs (the last stage) do not take.
  (local, localNotes) <- case reuse of
    Just (_, packed) | Options.cgLocalProducts codegen -> do
      (out, n) <- checkedStage "checked local products" (Linked.localProductsLinked (not . packed) resolved)
      pure (out, ["# typed local products: artifacts=" ++ show n | n > 0])
    -- RV32 has no register packs or reuse ABI. Project directly into
    -- locals, retaining the existing purity and duplication budget.
    Nothing | Backend.tgtW (oTarget opts) == 4, not (usesRawAbi opts), not (oBuiltin opts),
              Options.cgLocalProducts codegen -> do
      (out, n) <- checkedStage "checked RV32 local products" (Linked.localProductsLinked (const True) resolved)
      pure (out, ["# typed local products: artifacts=" ++ show n | n > 0])
    _ -> pure (resolved, [])
  -- ARC erasure routes the proven store through its consuming adapter.
  -- The allocation-free raw runtime and 32-bit ABI remain excluded.
  (built, trmcNotes) <-
    if oRaw opts || polProfile irPolicy `notElem` [HostedBase, QosApp, Builtin, BuiltinArc] || Backend.tgtW (oTarget opts) /= 8 || not (Options.cgTrmc codegen)
      then pure (local, [])
      else checkedStage "checked TRMC" (Linked.trmcLinked caseKnownOn local)
  -- A product parameter rebuilt at every recursive call travels as its
  -- fields (FPR_NO_FIELD_WORKERS=1 keeps the functions as written). The worker
  -- takes ordinary arguments on both word sizes. RV32 still returns boxed
  -- products and does not require the private register-result convention.
  (fielded, fieldNotes) <-
    if usesRawAbi opts || oBuiltin opts || not (Options.cgFieldWorkers codegen)
      then pure (built, [])
      else checkedStage "checked field workers" (Linked.fieldWorkersLinked built)
  -- Where the regions go is decided here, on the program the stages above
  -- made. The call regions are written into the checked code; the loops'
  -- regions are placed from the plan at emission. The stages below see the
  -- call regions and keep the planned loops' functions as they are.
  -- A std/sortedmap threaded from an empty map through a loop has one holder for
  -- every node: twins of the loop and of the walkers it calls write the
  -- nodes in place (Core.Typed.OwnedMaps). Before the regions, so a twin
  -- loop gets a region as any loop does; where reuse serves, as its twins
  -- write over cells.
  (ownedMaps, ownedMapNotes) <- case reuse of
    Just _ -> checkedStage "checked owned maps" (Linked.ownedMapsLinked fielded)
    _ -> pure (fielded, [])
  -- A list a loop maps over and hands to its own next turn has one holder
  -- for every cell and element: twins of the loop and of the map write
  -- them in place (Core.Typed.OwnedLists).
  (owned, ownedListNotes) <- case reuse of
    Just _ -> checkedStage "checked owned lists" (Linked.ownedListsLinked ownedMaps)
    _ -> pure (ownedMaps, [])
  let ownedNotes = ownedMapNotes ++ ownedListNotes
  (remaining, unusedNext) <- unused S.empty owned
  (regioned, plan) <- checkedStage "checked regions" (regions remaining)
  -- A function that answers one product on every path answers its fields in
  -- registers to the pattern bindings that take it apart
  -- (FPR_NO_PAIR_RETURNS=1 keeps the allocation).
  (returned, returnNotes) <-
    if productWidth < 2
      then pure (regioned, [])
      else checkedStage "checked product returns" (Linked.productReturnsLinked (loopMembers plan) productWidth regioned)
  -- A product built from the fields of a local that holds a cell of its own
  -- is written over that cell when reuse is enabled. Last: it reads the regions, and the twins build nothing.
  (reused, reuseNotes) <- case reuse of
    Just (members, scalarized) -> checkedStage "checked reuse" (Linked.reuseLinked scalarized (members plan) returned)
    _ -> pure (returned, [])
  -- A function that answers a small sum (an Option, a Result) on every path
  -- answers its discriminant and fields in registers to the cases that read
  -- it (Core.Typed.VariantReturns; FPR_NO_PAIR_RETURNS=1 keeps the cells).
  -- After reuse: a local that reuse writes a product over holds a cell.
  (variants, variantNotes) <-
    if productWidth < 2
      then pure (reused, [])
      else checkedStage "checked variant returns" (Linked.variantReturnsLinked (loopMembers plan) productWidth reused)
  -- A local whose value is a cheap tree of tests ending in one tuple or
  -- record (or an update over one record layout), at a width the copies
  -- above leave alone, and read only by field or only evaluated, answers
  -- its fields in registers (Core.Typed.LocalProducts, local packs). Last,
  -- as the erased optimizer's packs were (slice 6f deleted them): the
  -- twins are all made.
  (packs, packNotes) <- case reuse of
    Just (_, packed) | Options.cgLocalProducts codegen, any packed [2 .. 8] -> do
      (out, n) <- checkedStage "checked local packs" (Linked.localPacksLinked packed variants)
      pure (out, ["# typed local packs: artifacts=" ++ show n | n > 0])
    _ -> pure (variants, [])
  -- The twins have taken the calls of what they stand for. A planned loop stays: the
  -- plan's helpers are made from it.
  (final, unusedLast) <- unused (loopMembers plan) packs
  let dropped = unusedFirst + unusedNext + unusedLast
  pure (final, plan, notes, ["# typed map lookups: " ++ show lookups | lookups > 0] ++ localNotes ++ trmcNotes ++ fieldNotes ++ ownedNotes ++ returnNotes ++ reuseNotes ++ variantNotes ++ packNotes ++ ["# typed unused code: " ++ show dropped | dropped > 0])
  where
    unused kept = checkedStage "unused code" . Linked.unusedCodeLinked kept
    checkedStage label = either (Left . ((label ++ ": ") ++)) Right
