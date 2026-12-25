{-# LANGUAGE FlexibleContexts #-}
-- Native semantic passes operate on a complete owned program before erasure.
-- Layout authority stays attached to the closed product it helped construct.
module Core.Typed.Pipeline
  (ClosedProgram,TypedPass(..),runTypedPasses,closeProgram,specializeProgramWith,specializeProgramsWithDecisions,inlineProgramsWithDecisions,closedDecisions,closedTouched,planVectorReads,normalizeProgram,caseKnownProgram,mapLookupsProgram,localProductsProgram,localPacksProgram,resolveKnownProgram,closedArities,fusePrograms,fuseListProgramsWithHelpers,trmcPrograms,fieldWorkersPrograms,ownedMapsPrograms,ownedListsPrograms,productReturnsPrograms,variantReturnsPrograms,reusePrograms,unusedCodePrograms,callRegionsProgram,closedInput,closedDefinitions,closedLayouts,verifyClosedProgram) where
import qualified Core.Typed.Syntax as D
import Core.Typed.Program
import Core.Typed.Syntax
import Core.Typed.Layout
import Core.Typed.Close
import Core.Typed.Stage
import Core.Typed.Resolve
import Core.Typed.Callback
import qualified Core.Typed.Callback.Catalog as Callbacks
import qualified Core.Typed.Inline as Inline
import qualified Core.Typed.VectorRead as VectorRead
import qualified Core.Typed.Normalize as Normalize
import qualified Core.Typed.CaseKnown as CaseKnown
import qualified Core.Typed.MapLookups as MapLookups
import qualified Core.Typed.LocalProducts as LocalProducts
import qualified Core.Typed.Fusion as Fusion
import qualified Core.Typed.ListFusion as ListFusion
import qualified Core.Typed.Trmc as Trmc
import qualified Core.Typed.FieldWorkers as FieldWorkers
import Core.Typed.ReturnGraph (reachableReturns)
import qualified Core.Typed.ProductReturns as ProductReturns
import qualified Core.Typed.VariantReturns as VariantReturns
import qualified Core.Typed.Reuse as Reuse
import qualified Core.Typed.OwnedMaps as OwnedMaps
import qualified Core.Typed.OwnedLists as OwnedLists
import qualified Core.Region.Flow as RegionFlow
import Core.Typed.Verify (sameType)
import Type.Syntax (Scheme)
import Core.Typed.Walk (allBinders,referencedCode,referencedGlobals,reachableTwins)
import Core.Reachability (reachableFrom)
import Core.Identity (distinctBinderIds)
import Compiler.DataLayout
import Control.Monad.State.Strict
import Control.Monad (unless,foldM)
import Data.List (nub)
import Data.Maybe (mapMaybe)
import Core.Typed.Contract (contractVariables,sameContract)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data ClosedProgram=ClosedProgram Program Layouts (M.Map String ClosedFunction) [D.Decision] (S.Set String)

-- Explicit portable pass subset that profiles (such as Sol) can drive as data
-- without pulling in native-only passes (reuse, TRMC, regions, field workers).
data TypedPass
  = PassCaseKnown
  | PassNormalize
  | PassResolveKnown (M.Map String Int)
  | PassInline Int Int Int

runTypedPasses :: [TypedPass] -> ClosedProgram -> Either String ClosedProgram
runTypedPasses passes initial = foldM step initial passes
  where
    step p PassCaseKnown = caseKnownProgram S.empty p
    step p PassNormalize = normalizeProgram S.empty p
    step p (PassResolveKnown builtins) = resolveKnownProgram builtins S.empty p
    step p (PassInline rounds limit loopLimit) =
      (M.! ()) <$> inlineProgramsWithDecisions False rounds limit loopLimit (M.singleton () (S.empty, S.empty, p))

closedInput :: ClosedProgram -> Program
closedInput (ClosedProgram p _ _ _ _)=p

closedDefinitions :: ClosedProgram -> M.Map String ClosedFunction
closedDefinitions (ClosedProgram _ _ fs _ _)=fs

closedLayouts :: ClosedProgram -> Layouts
closedLayouts (ClosedProgram _ layouts _ _ _)=layouts

closedDecisions :: ClosedProgram -> [D.Decision]
closedDecisions (ClosedProgram _ _ _ ds _)=ds

-- Definitions the most recent pass rewrote. Everything else carries its
-- previous verification and erasure, so passes report exactly what they
-- touched and downstream consumers skip the rest.
closedTouched :: ClosedProgram -> S.Set String
closedTouched (ClosedProgram _ _ _ _ touched)=touched

closeProgram :: CallbackMode -> Layouts -> Program -> Either String ClosedProgram
closeProgram mode layouts input=do
  definitions<-M.traverseWithKey one (programFunctions input)
  let result=ClosedProgram input layouts definitions [] (M.keysSet definitions)
  verifyClosedEntries result definitions (const (pure ()))
  specializeProgramWith mode [] result
  where
    types=programTypes input
    one owner fn=do
      layout<-planVerifiedFunction (programNamespace input) (shapeLayouts layouts) types fn
      staged<-stageVerifiedFunction (programNamespace input) types (programArities input) (plannedFunction layout)
      let reserved=M.keysSet (programSchemas input)<>referencedGlobals (functionBody fn)
          fresh stem=do
            n<-get;put (n+1)
            let label=stem++"_"++show (n::Int)++"."++show (length owner)++"."++owner
            if label `S.member` reserved then fresh stem else pure label
      closed<-evalState (closeVerifiedWith (programSchemas input) (programNamespace input) fresh types (stagedFunction staged)) 0
      resolved<-resolveCalls types closed
      pure resolved

-- All templates come from checked owned programs in this checking namespace.
-- Cloned private code remains owned by the caller; referenced original code
-- remains owned by its provider and is carried only as an import declaration.
specializeProgramWith :: CallbackMode -> [ClosedProgram] -> ClosedProgram -> Either String ClosedProgram
specializeProgramWith PreserveCallbacks _ p=pure p
specializeProgramWith _ providers p=do
  -- Providers are opaque verified products. Check the new namespace/layout
  -- relationship here and verify the transformed output once below.
  mapM_ (\q->unless (programNamespace (closedInput q)==programNamespace input
    && constructorLayouts (closedLayouts q)==constructorLayouts layouts
    && shapeLayouts (closedLayouts q)==shapeLayouts layouts)
      (Left "typed pipeline: callback provider namespace/layout mismatch")) providers
  snapshot<-Callbacks.catalogPrograms (programTypes input) (map closedInput (p:providers)) catalog
  specializeSnapshot False S.empty snapshot (snapshotInterfaces snapshot) p
  where
    input=closedInput p;layouts=closedLayouts p
    catalog=M.unions (map closedDefinitions (p:providers))

-- Share a checked catalog across all linked artifacts. Constructor elision
-- selects a unique template owner without replacing an artifact's own stubs.
specializeProgramsWithDecisions :: Ord key => Bool -> CallbackMode -> M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key ClosedProgram)
specializeProgramsWithDecisions _ PreserveCallbacks inputs=Right (M.map snd inputs)
specializeProgramsWithDecisions reporting _ inputs=case map snd (M.elems inputs) of
  []->Right M.empty
  base:programs->do
    mapM_ (\p->unless (programNamespace (closedInput p)==programNamespace (closedInput base)
      && constructorLayouts (closedLayouts p)==constructorLayouts (closedLayouts base)
      && shapeLayouts (closedLayouts p)==shapeLayouts (closedLayouts base))
        (Left "typed pipeline: callback provider namespace/layout mismatch")) programs
    let owned=[M.withoutKeys (closedDefinitions p) elided | (elided,p)<-M.elems inputs]
        owners=M.unions owned
    unless (M.size owners==sum (map M.size owned)) (Left "typed pipeline: duplicate callback source owner")
    snapshot<-Callbacks.catalogPrograms (programTypes (closedInput base)) (map (closedInput . snd) (M.elems inputs)) owners
    let interfaces=snapshotInterfaces snapshot
    traverse (\(elided,p)->specializeSnapshot reporting elided snapshot interfaces p) inputs

snapshotInterfaces :: Callbacks.Catalog -> M.Map CodeId (String,Function)
snapshotInterfaces snapshot=M.fromList (concat
  [[(CodeId name,(name,closedRoot f))]
    ++[(key,(name,codeAsFunction c)) | (key,c)<-M.toList (closedCode f)]
  | (name,f)<-M.toList (Callbacks.catalogOwners snapshot)])

-- Elided definitions are constructor stubs another artifact owns and emits;
-- every linked pass transforms them there and passes this artifact's copy
-- through unchanged. Verification still covers them.
specializeSnapshot :: Bool -> S.Set String -> Callbacks.Catalog -> M.Map CodeId (String,Function) -> ClosedProgram -> Either String ClosedProgram
specializeSnapshot reporting elided snapshot templates p=do
  let input=closedInput p
  changed<-M.traverseWithKey (\name original->if name `S.member` elided then pure (original,[],False) else do
    output<-specializeClosedWithDecisions reporting (programNamespace input)
      (programTypes input) (programArities input) snapshot original
    pure (callbackClosed output,callbackDecisions output,callbackChanged output)) (closedDefinitions p)
  let definitions=M.map (\(f,_,_)->f) changed
      touched=S.fromList [name | (name,(_,_,True))<-M.toList changed]
  mapM_ (\origin->case M.lookup (cloneTemplate origin) templates of
    Just (owner,fn) | cloneSource origin==owner,
      map fst (cloneBindings origin)==map binderId (functionParameters fn)->pure ()
    _->Left "typed pipeline: clone source/parameter provenance disagrees")
    [origin | f<-M.elems definitions,origin<-M.elems (closedOrigins f)]
  let result=ClosedProgram input (closedLayouts p) definitions (closedDecisions p++concatMap (\(_,ds,_)->ds) (M.elems changed))
        touched
  verifyLinkedStep result
  pure result

-- All owned artifacts advance against one immutable snapshot per round.
-- Forbidden globals are linker-private source entries from other artifacts;
-- their bodies cannot be copied into a caller without an import contract.
inlineProgramsWithDecisions :: Ord key => Bool -> Int -> Int -> Int -> M.Map key (S.Set String,S.Set String,ClosedProgram) -> Either String (M.Map key ClosedProgram)
inlineProgramsWithDecisions reporting rounds limit loopLimit inputs=do
  unless (rounds>=0 && limit>=0 && loopLimit>=0) (Left "typed inline pipeline: negative round/node budget")
  let programs=[p | (_,_,p)<-M.elems inputs]
  case programs of
    []->pure M.empty
    base:_->do
      mapM_ (\p->unless (programNamespace (closedInput p)==programNamespace (closedInput base)
        && constructorLayouts (closedLayouts p)==constructorLayouts (closedLayouts base)
        && shapeLayouts (closedLayouts p)==shapeLayouts (closedLayouts base))
          (Left "typed inline pipeline: checking namespace/layout mismatch")) programs
      go rounds (M.map (\(_,_,p)->p) inputs)
  where
    -- A round that rewrote nothing is a fixed point: another round would
    -- rebuild the same catalogue and walk the same bodies to no effect.
    -- Touched names accumulate across rounds: the next erasure boundary diffs
    -- against the program as it was before the whole inline pass, not before
    -- the final round.
    go 0 programs=pure programs
    go remaining programs=do
      (advanced,anyChanged)<-step programs
      let merged=M.intersectionWith accumulate advanced programs
          accumulate (ClosedProgram i l ds dd t) (ClosedProgram _ _ _ _ prev)=ClosedProgram i l ds dd (t<>prev)
      if anyChanged then go (remaining-1) merged else pure merged
    step programs=do
      let allPrograms=M.elems programs
          owned=M.mapWithKey (\key p->let (_,elided,_)=inputs M.! key in M.withoutKeys (closedDefinitions p) elided) programs
          owners=M.unions (M.elems owned)
      unless (M.size owners==sum (map M.size (M.elems owned)))
        (Left "typed inline pipeline: duplicate source owner")
      let types=case allPrograms of (firstProgram:_) -> programTypes (closedInput firstProgram); [] -> error "typed inline pipeline: empty programs"
      snapshot<-Callbacks.catalogPrograms types (map closedInput allPrograms) owners
      inlining<-Inline.planInlining limit loopLimit snapshot
      advanced<-M.traverseWithKey (\key p->do
        let source=closedInput p
        let (forbidden,elided,_)=inputs M.! key
        changed<-M.traverseWithKey (\name original->if name `S.member` elided then pure (original,[],False) else do
          (output,decisions,touched)<-Inline.inlineClosedWithDecisions reporting forbidden (programNamespace source)
            (programTypes source) (programArities source) inlining original
          pure (output,decisions,touched)) (closedDefinitions p)
        let output=ClosedProgram source (closedLayouts p) (M.map (\(f,_,_)->f) changed)
              (closedDecisions p++concatMap (\(_,ds,_)->ds) (M.elems changed))
              (S.fromList [name | (name,(_,_,touched))<-M.toList changed,touched])
        verifyLinkedStep output
        pure output) programs
      pure (advanced,any (not . S.null . closedTouched) (M.elems advanced))

planVectorReads :: S.Set String -> ClosedProgram -> Either String ClosedProgram
planVectorReads elided input=do
  let types=programTypes (closedInput input)
      root f=let (body,planned)=VectorRead.planReads (functionBody f) in Right (f {functionBody=body},planned)
      code c=let (body,planned)=VectorRead.planReads (codeBody c) in Right (c {codeBody=body},planned)
  stepped<-M.traverseWithKey (\name f->if name `S.member` elided then pure (f,False)
    else mapClosedChanged types root code f) (closedDefinitions input)
  let output=ClosedProgram (closedInput input) (closedLayouts input) (M.map fst stepped) (closedDecisions input)
        (S.fromList [name | (name,(_,planned))<-M.toList stepped,planned])
  verifyLinkedStep output
  pure output

normalizeProgram :: S.Set String -> ClosedProgram -> Either String ClosedProgram
normalizeProgram elided input=do
  let types=programTypes (closedInput input)
  stepped<-M.traverseWithKey (\name f->if name `S.member` elided then pure (f,False)
    else Normalize.normalizeClosed types f) (closedDefinitions input)
  let output=ClosedProgram (closedInput input) (closedLayouts input) (M.map fst stepped) (closedDecisions input)
        (S.fromList [name | (name,(_,changed))<-M.toList stepped,changed])
  verifyLinkedStep output
  pure output

caseKnownProgram :: S.Set String -> ClosedProgram -> Either String ClosedProgram
caseKnownProgram elided input=do
  let types=programTypes (closedInput input)
  stepped<-M.traverseWithKey (\name f->if name `S.member` elided then pure (f,False)
    else CaseKnown.caseKnownClosed types f) (closedDefinitions input)
  let output=ClosedProgram (closedInput input) (closedLayouts input) (M.map fst stepped) (closedDecisions input)
        (S.fromList [name | (name,(_,changed))<-M.toList stepped,changed])
  verifyLinkedStep output
  pure output

-- Lookups by a known comparator (Core.Typed.MapLookups): `hashes`, the
-- std/sortedmap modules; `candidates`, the comparators of the artifact's empty
-- maps by rank, of which a function uses those its program declares;
-- `callers`, the definitions that name a walker (no other is looked at).
-- std/sortedmap's own code and the clones made from it are left as they are.
-- The number of calls that got the test.
mapLookupsProgram :: S.Set String -> [M.Map String Scheme] -> S.Set String -> S.Set String -> ClosedProgram -> Either String (ClosedProgram,Int)
mapLookupsProgram hashes candidates callers elided input=do
  let types=programTypes (closedInput input)
      visible=[M.restrictKeys (programSchemas (closedInput input)) (M.keysSet rank) | rank<-candidates]
      sites=M.restrictKeys (closedDefinitions input)
        (S.filter (\name->name `S.notMember` elided && not (MapLookups.ownedByMap hashes name)) callers)
  stepped<-traverse (MapLookups.mapLookupsClosed types hashes visible) sites
  let changed=M.filter ((>0) . snd) stepped
      output=ClosedProgram (closedInput input) (closedLayouts input) (M.map fst changed `M.union` closedDefinitions input)
        (closedDecisions input) (M.keysSet changed)
  unless (M.null changed) (verifyLinkedStep output)
  pure (output,sum (map snd (M.elems changed)))

-- Local products (Core.Typed.LocalProducts); `copied`: the widths whose
-- cheap trees are copied per field.
localProductsProgram :: (Int -> Bool) -> S.Set String -> ClosedProgram -> Either String ClosedProgram
localProductsProgram copied elided input=do
  let types=programTypes (closedInput input)
      namespace=programNamespace (closedInput input)
  stepped<-M.traverseWithKey (\name f->if name `S.member` elided then pure (f,False)
    else LocalProducts.localProductsClosed namespace types copied f) (closedDefinitions input)
  let output=ClosedProgram (closedInput input) (closedLayouts input) (M.map fst stepped) (closedDecisions input)
        (S.fromList [name | (name,(_,changed))<-M.toList stepped,changed])
  verifyLinkedStep output
  pure output

-- Local packs (Core.Typed.LocalProducts.localPacksClosed), the last link
-- stage; `packed`: the widths whose cheap trees answer in registers.
localPacksProgram :: (Int -> Bool) -> S.Set String -> ClosedProgram -> Either String ClosedProgram
localPacksProgram packed elided input=do
  let types=programTypes (closedInput input)
  stepped<-M.traverseWithKey (\name f->if name `S.member` elided then pure (f,False)
    else LocalProducts.localPacksClosed types packed f) (closedDefinitions input)
  let output=ClosedProgram (closedInput input) (closedLayouts input) (M.map fst stepped) (closedDecisions input)
        (S.fromList [name | (name,(_,changed))<-M.toList stepped,changed])
  verifyLinkedStep output
  pure output

-- the physical arity of every definition this product owns
closedArities :: ClosedProgram -> M.Map String Int
closedArities=programArities . closedInput

resolveKnownProgram :: M.Map String Int -> S.Set String -> ClosedProgram -> Either String ClosedProgram
resolveKnownProgram linked elided input=do
  let types=programTypes (closedInput input)
  stepped<-M.traverseWithKey (\name f->if name `S.member` elided then pure (f,False)
    else resolveKnownClosed types (programArities (closedInput input) `M.union` linked) f) (closedDefinitions input)
  let output=ClosedProgram (closedInput input) (closedLayouts input) (M.map fst stepped) (closedDecisions input)
        (S.fromList [name | (name,(_,changed))<-M.toList stepped,changed])
  verifyLinkedStep output
  pure output

fusePrograms :: Ord key => M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (ClosedProgram,[Fusion.FusionNote]))
fusePrograms inputs=case map snd (M.elems inputs) of
  []->pure M.empty
  base:programs->do
    mapM_ (\p->unless (programNamespace (closedInput p)==programNamespace (closedInput base)
      && constructorLayouts (closedLayouts p)==constructorLayouts (closedLayouts base)
      && shapeLayouts (closedLayouts p)==shapeLayouts (closedLayouts base))
        (Left "typed fusion pipeline: checking namespace/layout mismatch")) programs
    let owned=[M.withoutKeys (closedDefinitions p) elided | (elided,p)<-M.elems inputs]
        owners=M.unions owned
        types=programTypes (closedInput base)
    unless (M.size owners==sum (map M.size owned)) (Left "typed fusion pipeline: duplicate source owner")
    snapshot<-Callbacks.catalogPrograms types (map (closedInput . snd) (M.elems inputs)) owners
    let plan=Fusion.planFusion snapshot
    traverse (\(elided,p)->do
      changed<-M.traverseWithKey (\name f->if S.member name elided then pure (f,[],False)
        else Fusion.fuseClosed (programNamespace (closedInput p)) types plan f) (closedDefinitions p)
      let output=ClosedProgram (closedInput p) (closedLayouts p) (M.map (\(f,_,_)->f) changed) (closedDecisions p)
            (S.fromList [name | (name,(_,_,fused))<-M.toList changed,fused])
      verifyLinkedStep output
      pure (output,concatMap (\(_,notes,_)->notes) (M.elems changed))) inputs

-- Share the existing catalog with bounded helper exposure. Rebuilding and
-- relinking the whole program for a separate preliminary inline pass costs
-- more than the transformation itself on large dependency graphs.
fuseListProgramsWithHelpers :: Ord key => Bool -> Bool -> M.Map key (S.Set String,S.Set String,ClosedProgram) -> Either String (M.Map key (ClosedProgram,[Fusion.FusionNote]))
fuseListProgramsWithHelpers reporting helpers inputs=case [p | (_,_,p)<-M.elems inputs] of
  []->pure M.empty
  base:programs->do
    mapM_ (\p->unless (programNamespace (closedInput p)==programNamespace (closedInput base)
      && constructorLayouts (closedLayouts p)==constructorLayouts (closedLayouts base)
      && shapeLayouts (closedLayouts p)==shapeLayouts (closedLayouts base))
        (Left "typed list fusion pipeline: checking namespace/layout mismatch")) programs
    let owned=[M.withoutKeys (closedDefinitions p) elided | (_,elided,p)<-M.elems inputs]
        owners=M.unions owned
        types=programTypes (closedInput base)
    unless (M.size owners==sum (map M.size owned)) (Left "typed list fusion pipeline: duplicate source owner")
    snapshot<-Callbacks.catalogPrograms types (map (closedInput . (\(_,_,p)->p)) (M.elems inputs)) owners
    let reverses = snd (Trmc.reverseHelpers snapshot)
    inlining<-Inline.planListHelpers 24 24 snapshot
    traverse (\(forbidden,elided,p)->do
      changed<-M.traverseWithKey (\name f->if S.member name elided then pure (f,[],[],False) else do
        (exposed,decisions,inlined)<-if not helpers || not (Inline.hasListHelperPipeline inlining f) then pure (f,[],False) else
          Inline.inlineClosedWithDecisions reporting forbidden (programNamespace (closedInput p))
            types (programArities (closedInput p)) inlining f
        (output,notes,fused)<-ListFusion.fuseListClosedAfterInline reverses inlined (programNamespace (closedInput p)) types snapshot (Callbacks.catalogLibrary snapshot) exposed
        pure (output,notes,decisions,inlined || fused)) (closedDefinitions p)
      let output=ClosedProgram (closedInput p) (closedLayouts p) (M.map (\(f,_,_,_)->f) changed)
            (closedDecisions p++concatMap (\(_,_,ds,_)->ds) (M.elems changed))
            (S.fromList [name | (name,(_,_,_,touched))<-M.toList changed,touched])
      verifyLinkedStep output
      pure (output,concatMap (\(_,notes,_,_)->notes) (M.elems changed))) inputs

-- `known`: a function where an append was built gets the case of known
-- constructor after TRMC (CaseKnown.caseKnownAfterTrmcClosed): where the
-- first list is a literal, its first cell is not built.
trmcPrograms :: Ord key => Bool -> M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (ClosedProgram,(Int,Int)))
trmcPrograms known inputs=case map snd (M.elems inputs) of
  []->pure M.empty
  base:programs->do
    mapM_ (\p->unless (programNamespace (closedInput p)==programNamespace (closedInput base)
      && constructorLayouts (closedLayouts p)==constructorLayouts (closedLayouts base)
      && shapeLayouts (closedLayouts p)==shapeLayouts (closedLayouts base))
        (Left "typed TRMC pipeline: checking namespace/layout mismatch")) programs
    let owned=[M.withoutKeys (closedDefinitions p) elided | (elided,p)<-M.elems inputs]
        owners=M.unions owned
        types=programTypes (closedInput base)
    unless (M.size owners==sum (map M.size owned)) (Left "typed TRMC pipeline: duplicate source owner")
    snapshot<-Callbacks.catalogPrograms types (map (closedInput . snd) (M.elems inputs)) owners
    let plan=Trmc.planTrmc snapshot
    traverse (\(elided,p)->do
      changed<-M.traverseWithKey (\name f->if S.member name elided then pure (f,0,0,False)
        else do
          stepped@(f',loops,appends,rewritten)<-Trmc.trmcClosed (programNamespace (closedInput p)) types plan f
          if not known || appends==0 then pure stepped else do
            (f'',_)<-CaseKnown.caseKnownAfterTrmcClosed (programNamespace (closedInput p)) types f'
            pure (f'',loops,appends,rewritten)) (closedDefinitions p)
      let output=ClosedProgram (closedInput p) (closedLayouts p) (M.map (\(f,_,_,_)->f) changed) (closedDecisions p)
            (S.fromList [name | (name,(_,_,_,rewritten))<-M.toList changed,rewritten])
      verifyLinkedStep output
      pure (output,(sum [l | (_,l,_,_)<-M.elems changed],sum [a | (_,_,a,_)<-M.elems changed]))) inputs

-- Product returns: a function that answers one product shape on every path
-- gets a twin that answers the fields in registers, and pattern bindings of
-- its calls anywhere in the image call the twin. `most`: the widest product
-- the target returns in registers. The count is the twins.
-- Call regions, where region placement planned them
-- (Compiler.Native.Regions.planPrograms): `targets` gives, for a function, the
-- callees whose saturated calls in it wait under a pending region. The
-- functions of the planned loops (`members`) are left as they are: their
-- bodies are copied into the loop's helpers when the plan is settled.
-- Nothing: no call was wrapped.
callRegionsProgram :: M.Map String Int -> M.Map String (S.Set String) -> S.Set String -> S.Set String -> ClosedProgram -> Either String (Maybe ClosedProgram)
callRegionsProgram arities targets members elided p=do
  stepped<-traverse one (M.withoutKeys (closedDefinitions p) elided)
  let changed=M.keysSet (M.filter snd stepped)
  if S.null changed then pure Nothing else do
    let output=ClosedProgram (closedInput p) (closedLayouts p) (M.map fst stepped `M.union` closedDefinitions p) (closedDecisions p) changed
    verifyLinkedStep output
    pure (Just output)
  where
    types=programTypes (closedInput p)
    wrap f
      | functionName f `S.member` members=(functionBody f,False)
      | otherwise=RegionFlow.wrapCalls arities (M.findWithDefault S.empty (functionName f) targets) (RegionFlow.scope f) (functionBody f)
    one f=do
      let (rootBody,rootChanged)=wrap (closedRoot f)
          codes=M.map (wrap . codeAsFunction) (closedCode f)
      if not (rootChanged || any snd (M.elems codes)) then pure (f,False) else do
        g<-rewriteClosed types (\root owned->Right (root {functionBody=rootBody},M.mapWithKey (\k c->c {codeBody=fst (codes M.! k)}) owned)) f
        pure (g,True)

-- Constructor reuse (Core.Typed.Reuse) in the definitions this product
-- owns. `resetting`: the functions that may reset the pool, over the whole
-- image. Nothing: no product is built over a cell.
-- Constructor reuse over every artifact of the image. A definition whose
-- result can be built over a parameter's cell gets a consuming worker
-- (Core.Typed.Reuse.Plan) where some call in the image would hand it a cell;
-- the worker lives with its definition, and callers import its contract.
-- The count: products built over a cell and cells handed to a worker. The
-- notes name the workers that were planned and not made.
reusePrograms :: Ord key => (Int -> Bool) -> S.Set String -> M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (Maybe ClosedProgram),Int,[String])
reusePrograms scalarized resetting inputs=case map snd (M.elems inputs) of
  []->pure (M.empty,0,[])
  base:_->do
    let owned=M.map (\(elided,p)->M.withoutKeys (closedDefinitions p) elided) inputs
        types=programTypes (closedInput base)
        namespace=programNamespace (closedInput base)
        everything=concatMap M.elems (M.elems owned)
        candidates=M.fromList (take 128 (mapMaybe (Reuse.planClosed resetting) everything))
        -- only a definition that calls a candidate can hand it a cell
        calls f=or [M.member g candidates | body<-functionBody (closedRoot f):map codeBody (M.elems (closedCode f)),
          x<-FieldWorkers.nodes body,Just (FieldWorkers.DefinitionCallee g,_)<-[FieldWorkers.calleeOf x]]
        reached=S.unions [Reuse.handedClosed namespace scalarized resetting candidates f | not (M.null candidates),f<-everything,calls f]
        wanted=M.restrictKeys candidates reached
        attempt f=either (const (f,Nothing)) (\(g,n)->(g,if n>0 then Just g else Nothing)) (Reuse.workerClosed namespace types resetting wanted f)
        made=M.map (M.map attempt) owned
        contracts=M.unions [closedOwnedContracts g | defs<-M.elems made,(_,Just g)<-M.elems defs]
        -- a worker is used only where it is as general as its definition
        general c=contractVariables c==(S.empty,S.empty)
        plans=M.mapMaybe (\plan->case M.lookup (Reuse.planKey plan) contracts of
          Just c | general c->Just plan {Reuse.planContract=Just c}
          _->Nothing) wanted
        refused=[name | name<-M.keys wanted,M.notMember name plans]
        -- a worker that is not used is not kept
        keep defs=M.mapWithKey (\name (f,g)->case g of
          Just w | M.member name plans->(w,True)
          _->(original name f,False)) defs
        original name f=M.findWithDefault f name (M.unions (M.elems owned))
        withWorkers=M.map keep made
    library<-codeLibrary [w | defs<-M.elems withWorkers,(w,True)<-M.elems defs]
    stepped<-traverse (traverse (\(f,worker)->do
      (g,n)<-Reuse.reuseClosed namespace types scalarized resetting plans (if M.null plans then f else mergeClosedLibrary library f)
      pure (if n>0 then g else f,n,worker || n>0))) withWorkers
    outputs<-M.traverseWithKey (\key defs->do
      let (_,p)=inputs M.! key
          changed=S.fromList [name | (name,(_,_,True))<-M.toList defs]
      if S.null changed then pure Nothing else do
        let output=ClosedProgram (closedInput p) (closedLayouts p) (M.map (\(f,_,_)->f) defs `M.union` closedDefinitions p) (closedDecisions p) changed
        verifyLinkedStep output
        pure (Just output)) stepped
    let total=sum [n | defs<-M.elems stepped,(_,n,_)<-M.elems defs]
        workers=length [() | defs<-M.elems withWorkers,(_,True)<-M.elems defs]
    pure (outputs,total,["# typed consuming workers: "++show workers | workers>0]++["# typed consuming worker not made: "++name | name<-refused])

productReturnsPrograms :: Ord key => S.Set String -> Int -> M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (Maybe ClosedProgram),Int)
productReturnsPrograms planned most = returnPrograms "product" plan
  where
    plan base functions =
      let input = closedInput base
          types = programTypes input
          answers = M.fromList (concatMap (ProductReturns.answersClosed types) functions)
          known = ProductReturns.admitted planned 1 most answers
          sites = S.unions (map (ProductReturns.sitesClosed known answers) functions)
          calls f = [g | Just ls <- [ProductReturns.answerLeaves =<< M.lookup f answers], ProductReturns.Call g <- ls]
          wanted = reachableReturns calls sites
      in ReturnPlan wanted
           (ProductReturns.twinsClosed (programNamespace input) types known answers wanted)
           (ProductReturns.redirectReturnsClosed types known answers)

variantReturnsPrograms :: Ord key => S.Set String -> Int -> M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (Maybe ClosedProgram),Int)
variantReturnsPrograms planned most = returnPrograms "variant" plan
  where
    plan base functions =
      let input = closedInput base
          types = programTypes input
          layouts = constructorLayouts (closedLayouts base)
          answers = M.fromList (concatMap (VariantReturns.answersClosed types layouts most) functions)
          known = VariantReturns.admitted planned answers
          sites = S.unions (map (VariantReturns.sitesClosed layouts known answers) functions)
          calls f = [g | Just ls <- [VariantReturns.answerLeaves =<< M.lookup f answers], VariantReturns.Forward g _ _ <- ls]
          wanted = reachableReturns calls sites
      in ReturnPlan wanted
           (VariantReturns.twinsClosed (programNamespace input) types known answers wanted)
           (VariantReturns.redirectClosed types layouts known answers)

data ReturnPlan = ReturnPlan (S.Set FieldWorkers.Callee)
  (CodeLibrary -> ClosedFunction -> Either String (ClosedFunction,Int))
  (CodeLibrary -> ClosedFunction -> Either String (ClosedFunction,Bool))

-- Create demanded workers with their owner before redirecting any callers.
-- The second library includes the new contracts, including cross-unit ones.
returnPrograms :: Ord key => String -> (ClosedProgram -> [ClosedFunction] -> ReturnPlan)
  -> M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (Maybe ClosedProgram),Int)
returnPrograms kind plan inputs = case map snd (M.elems inputs) of
  [] -> pure (M.empty,0)
  base:rest -> do
    let compatible p = programNamespace (closedInput p) == programNamespace (closedInput base)
                    && constructorLayouts (closedLayouts p) == constructorLayouts (closedLayouts base)
                    && shapeLayouts (closedLayouts p) == shapeLayouts (closedLayouts base)
        problem why = Left ("typed " ++ kind ++ " returns pipeline: " ++ why)
        owned = M.map (\(elided,p) -> M.withoutKeys (closedDefinitions p) elided) inputs
        functions = concatMap M.elems (M.elems owned)
    unless (all compatible rest) (problem "checking namespace/layout mismatch")
    unless (M.size (M.unions (M.elems owned)) == sum (map M.size (M.elems owned))) (problem "duplicate source owner")
    let ReturnPlan wanted make redirect = plan base functions
    if S.null wanted then pure (M.map (const Nothing) inputs,0) else do
      sourceLibrary <- codeLibrary functions
      workers <- traverse (traverse (make sourceLibrary)) owned
      let made = sum [n | defs <- M.elems workers, (_,n) <- M.elems defs]
      -- A twin forwarding to another owner switches from a global to
      -- private code. That can change its rigid variables. Recreate only
      -- callers with stale declarations from the original worker snapshot,
      -- checking them again against the final provider contracts.
      let bodies defs = [f | unit <- M.elems defs, (f,_) <- M.elems unit]
          publish defs = codeLibrary (bodies defs)
          rewrite library (f,n) = do
            (g,moved) <- redirect library f
            pure (g,moved || n > 0)
          settle fuel defs = do
            let contracts = M.unions (map closedOwnedContracts (bodies defs))
                stale (f,_) = any (\(k,c) -> maybe False (not . sameContract c) (M.lookup k contracts))
                                  (M.toList (closedImports f))
                pending = M.map (M.filter stale) defs
            if all M.null pending then pure defs else do
              unless (fuel > 0) (problem "worker imports did not stabilize")
              library <- publish defs
              revised <- traverse (traverse (rewrite library))
                (M.intersectionWith (\unit need -> M.restrictKeys unit (M.keysSet need)) workers pending)
              settle (fuel-1) (M.unionWith M.union revised defs)
      workerLibrary <- publish workers
      redirected <- traverse (traverse (rewrite workerLibrary)) workers >>= settle made
      outputs <- M.traverseWithKey (\key defs -> do
        let (_,p) = inputs M.! key
            changed = M.keysSet (M.filter snd defs)
        if S.null changed then pure Nothing else do
          let output = ClosedProgram (closedInput p) (closedLayouts p)
                (M.map fst defs `M.union` closedDefinitions p) (closedDecisions p) changed
          verifyLinkedStep output
          pure (Just output)) redirected
      pure (outputs,made)

-- Private code that nothing in the image reaches any more. A pass that gives a call a
-- copy of its own, or a function a twin, leaves what was called before where it stood:
-- it is dropped here, so that no later pass works on it and no program carries it.
-- `kept`: names that a plan for a later stage refers to. The count is the entries.
unusedCodePrograms :: Ord key => S.Set String -> M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (Maybe ClosedProgram),Int)
unusedCodePrograms kept inputs=do
  let owned=M.map (\(elided,p)->M.withoutKeys (closedDefinitions p) elided) inputs
      definitions=concatMap M.elems (M.elems owned)
      codes=M.unions (map closedCode definitions)
      reached=S.toList . referencedCode
      live=reachableFrom (maybe [] (reached . codeBody) . (`M.lookup` codes)) S.empty
        ([key | key@(CodeId name)<-M.keys codes,name `S.member` kept]++concatMap (reached . functionBody . closedRoot) definitions)
      unused=(S.\\ live) . M.keysSet . closedCode
      without types f=rewriteClosedWithOrigins types (\root own origins->
        pure (root,M.restrictKeys own live,M.restrictKeys origins live)) f
  outputs<-M.traverseWithKey (\key defs->do
    let (_,p)=inputs M.! key
        shrinking=M.filter (not . S.null . unused) defs
    if M.null shrinking then pure Nothing else do
      smaller<-traverse (without (programTypes (closedInput p))) shrinking
      let output=ClosedProgram (closedInput p) (closedLayouts p) (smaller `M.union` closedDefinitions p)
            (closedDecisions p) (M.keysSet smaller)
      verifyLinkedStep output
      pure (Just output)) owned
  pure (outputs,sum (map (S.size . unused) definitions))

-- Field workers are private entries of the definition they serve. The pass
-- sees the whole image: a product built at a call in one artifact is a
-- reason for a worker in another, and that call then reaches the worker.
-- Rounds: a worker made in one round is a reason for a worker in the next,
-- for a function that hands its parameter on. Then every call in the image
-- that builds a wrapper's product reaches the worker. Nothing: the artifact
-- is as it was. The count is the workers.
-- Owned maps (Core.Typed.OwnedMaps): the twins that write a std/sortedmap in
-- place, and the call sites that enter them with an empty map. A twin is
-- code of the definition it is a twin of, and is kept only when a site
-- reaches it.
ownedMapsPrograms :: Ord key => M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (Maybe ClosedProgram),Int,[String])
ownedMapsPrograms inputs=case map snd (M.elems inputs) of
  []->pure (M.empty,0,[])
  base:_->do
    let owned=M.map (\(elided,p)->M.withoutKeys (closedDefinitions p) elided) inputs
        types=programTypes (closedInput base)
        namespace=programNamespace (closedInput base)
        current=M.unions (M.elems owned)
        -- std/sortedmap, and std/map: the module whose _insGo builds with `_pair`
        hashes=MapLookups.stdMapHashes (M.keysSet current) `S.union`
          S.fromList [h | n<-M.keys current,("_insGo",'@':h)<-[break (=='@') n],M.member ("_pair@"++h) current]
        nothing=(M.map (const Nothing) inputs,0,[])
    if S.null hashes then pure nothing else do
      let definitions=M.fromList [(name,closedRoot f) | (name,f)<-M.toList current,M.null (closedCode f)]
          -- one pass over each body: what it calls, and whether it names
          -- an empty map. Every later question is asked of this first.
          summary body=
            let xs=FieldWorkers.nodes body
            in (S.fromList [c | x<-xs,Just (c,_,_)<-[OwnedMaps.callOf x]],
                or [emptyName g | x<-xs,Var (Global g _)<-[exprNode x]])
          emptyName g=case break (=='@') g of
            (b,'@':h)->(b=="strings" || b=="ints" || b=="empty") && S.member h hashes
            _->False
          summaries=M.fromList ([((name,Nothing),summary (functionBody (closedRoot f))) | (name,f)<-M.toList current]
            ++[((name,Just k),summary (codeBody c)) | (name,f)<-M.toList current,(k,c)<-M.toList (closedCode f)])
          summaryOf name e=summaries M.! (name,case OwnedMaps.entryCallee e of FieldWorkers.CodeCallee k->Just k;_->Nothing)
          sitable=or (map snd (M.elems summaries))
          entries=[(name,e) | sitable,(name,f)<-M.toList current,e<-OwnedMaps.entriesOf f]
          arity=length . OwnedMaps.entryParameters
          -- tree walkers (std/sortedmap), in two rounds: round 0 builds
          -- sub-walkers (_popMin, _joinRight, _joinLeft, _insGo) that do not
          -- call _glue/_join; round 1 builds _remGo, _altGo, _splitGo with
          -- round 0's twins in scope so inlined _glue/_join call them.
          subHelperCalls name e=any (\c->case c of
            FieldWorkers.DefinitionCallee n->case break (=='@') n of
              (b,'@':h)->(b=="_glue" || b=="_join") && S.member h hashes
              _->False
            _->False) (S.toList (fst (summaryOf name e)))
          mapWalkerRound known pred'=[(name,OwnedMaps.entryCallee e,OwnedMaps.Twin slot (codeId code) (arity e) (OwnedMaps.walkerContract hashes e),code)
            | (name,e)<-entries,pred' name e,M.notMember (OwnedMaps.entryCallee e) known,
              Just (Right (slot,code))<-[OwnedMaps.walkerTwin namespace types hashes definitions known e]]
          mapWalkers0=mapWalkerRound M.empty (\n e->not (subHelperCalls n e))
          mapWalkers1=mapWalkerRound (twinsOf mapWalkers0) (\_ _->True)
          -- trie walkers (std/map), in two tiers: a copy specialized to
          -- its first step calls the general walker
          copying name e=S.member (FieldWorkers.DefinitionCallee "nodeWith") (fst (summaryOf name e))
          trie known=[(name,OwnedMaps.entryCallee e,OwnedMaps.Twin slot (codeId code) (arity e) contract,code)
            | (name,e)<-entries,copying name e,M.notMember (OwnedMaps.entryCallee e) known,
              Just (slot,contract,code)<-[OwnedMaps.trieWalkerTwin namespace hashes known e]]
          tries0=trie M.empty
          tries1=if null tries0 then [] else trie (twinsOf tries0)
          walkerTwins=mapWalkers0++mapWalkers1++tries0++tries1
          twinsOf made=M.fromList [(callee,twin) | (_,callee,twin,_)<-made]
          walkers=twinsOf walkerTwins
          tier t callable=[(name,OwnedMaps.entryCallee e,OwnedMaps.Twin slot (codeId code) (arity e) False,code)
            | not (M.null walkers),let wanted=M.keysSet walkers `S.union` M.keysSet callable,(name,e)<-entries,
              M.notMember (OwnedMaps.entryCallee e) callable,
              not (S.null (fst (summaryOf name e) `S.intersection` wanted)),Just (slot,code)<-[OwnedMaps.ownerTwin namespace hashes t walkers callable e]]
          ops0=tier OwnedMaps.OpTier M.empty
          ops1=if null ops0 then [] else tier OwnedMaps.OpTier (twinsOf ops0)
          ops=ops0++ops1
          loops=tier OwnedMaps.LoopTier (twinsOf ops)
          handers=tier OwnedMaps.EntryTier (twinsOf ops `M.union` twinsOf loops)
          plans=twinsOf loops `M.union` twinsOf handers
          planned=M.keysSet plans
          site name k label binders body=case summaries M.! (name,k) of
            (calls,True) | not (S.null (calls `S.intersection` planned))->
              OwnedMaps.ownedSites namespace types hashes definitions plans (name++"/"++label) binders body
            _->pure (body,0)
      -- the sites first: they say which twins are wanted
      sited<-M.traverseWithKey (\name f->do
        (root,n)<-site name Nothing "" (functionParameters (closedRoot f)) (functionBody (closedRoot f))
        codes<-traverse (\c->let CodeId k=codeId c in site name (Just (codeId c)) k (codeCaptures c++codeParameters c) (codeBody c)) (closedCode f)
        pure (root,M.map fst codes,n+sum (map snd (M.elems codes)))) (if M.null plans then M.empty else current)
      let entered=sum [n | (_,_,n)<-M.elems sited]
      if entered==0 then pure nothing else do
        let stages=[mapWalkers0,mapWalkers1,tries0,tries1,ops0,ops1,loops,handers]
            byKey=M.fromList [(OwnedMaps.twinKey twin,code) | made<-stages,(_,_,twin,code)<-made]
            used=reachableTwins byKey (concat [root:M.elems codes | (root,codes,n)<-M.elems sited,n>0])
            -- a stage's twins, added to their definitions
            install defs made=do
              let new=M.fromListWith M.union [(name,M.singleton (codeId code) code) | (name,_,twin,code)<-made,S.member (OwnedMaps.twinKey twin) used]
              if M.null new then pure defs else do
                library<-codeLibrary (M.elems defs)
                added<-M.traverseWithKey (\name codes->
                  rewriteClosed types (\root old->pure (root,codes `M.union` old)) (mergeClosedLibrary library (defs M.! name))) new
                pure (added `M.union` defs)
        withTwins<-foldM install current stages
        library<-codeLibrary (M.elems withTwins)
        final<-M.traverseWithKey (\name f->case M.lookup name sited of
          Just (root,codes,n) | n>0->rewriteClosed types (\r old->pure (r {functionBody=root},
            M.mapWithKey (\k c->maybe c (\b->c {codeBody=b}) (M.lookup k codes)) old)) (mergeClosedLibrary library f)
          _->pure f) withTwins
        let touched=S.fromList ([name | made<-stages,(name,_,twin,_)<-made,S.member (OwnedMaps.twinKey twin) used]
              ++[name | (name,(_,_,n))<-M.toList sited,n>0])
        outputs<-M.traverseWithKey (\key defs->do
          let (_,p)=inputs M.! key
              changed=touched `S.intersection` M.keysSet defs
          if S.null changed then pure Nothing else do
            let output=ClosedProgram (closedInput p) (closedLayouts p) (M.restrictKeys final changed `M.union` closedDefinitions p) (closedDecisions p) changed
            verifyLinkedStep output
            pure (Just output)) owned
        pure (outputs,entered,["# typed owned maps: "++show entered++" sites, "++show (S.size used)++" twins"])

-- Owned lists (Core.Typed.OwnedLists): twins local to one function.
ownedListsPrograms :: Ord key => M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (Maybe ClosedProgram),Int,[String])
ownedListsPrograms inputs=do
  outputs<-traverse (\(elided,p)->do
    let types=programTypes (closedInput p)
        namespace=programNamespace (closedInput p)
        plans=M.mapMaybe (\f->OwnedLists.ownedLists namespace (closedRoot f) (closedCode f)) (M.withoutKeys (closedDefinitions p) elided)
    if M.null plans then pure (Nothing,0,0) else do
      rewritten<-M.traverseWithKey (\name (root,codes,_)->
        rewriteClosed types (\_ old->pure (root,codes `M.union` old)) (closedDefinitions p M.! name)) plans
      let output=ClosedProgram (closedInput p) (closedLayouts p) (rewritten `M.union` closedDefinitions p) (closedDecisions p) (M.keysSet plans)
      verifyLinkedStep output
      pure (Just output,sum [n | (_,_,n)<-M.elems plans],sum [M.size codes | (_,codes,_)<-M.elems plans])) inputs
  let entered=sum [n | (_,n,_)<-M.elems outputs]
      twins=sum [n | (_,_,n)<-M.elems outputs]
  pure (M.map (\(o,_,_)->o) outputs,entered,["# typed owned lists: "++show entered++" sites, "++show twins++" code entries" | entered>0])

fieldWorkersPrograms :: Ord key => M.Map key (S.Set String,ClosedProgram) -> Either String (M.Map key (Maybe ClosedProgram),Int)
fieldWorkersPrograms inputs=case map snd (M.elems inputs) of
  []->pure (M.empty,0)
  base:programs->do
    mapM_ (\p->unless (programNamespace (closedInput p)==programNamespace (closedInput base)
      && constructorLayouts (closedLayouts p)==constructorLayouts (closedLayouts base)
      && shapeLayouts (closedLayouts p)==shapeLayouts (closedLayouts base))
        (Left "typed field workers pipeline: checking namespace/layout mismatch")) programs
    let owned=M.map (\(elided,p)->M.withoutKeys (closedDefinitions p) elided) inputs
        types=programTypes (closedInput base)
        namespace=programNamespace (closedInput base)
        blocked=FieldWorkers.blockedCallees (concatMap M.elems (M.elems owned))
        sole=FieldWorkers.soleConstructors types
    unless (M.size (M.unions (M.elems owned))==sum (map M.size (M.elems owned))) (Left "typed field workers pipeline: duplicate source owner")
    rounds types namespace sole blocked (8::Int) M.empty owned 0 S.empty
  where
    rounds types namespace sole blocked left forwards owned made touched
      | left<=0=finish types forwards owned made touched
      | otherwise=do
          let everything=concatMap M.elems (M.elems owned)
              supplied=spread sole (concatMap FieldWorkers.passedClosed everything)
                (M.map nub (M.unionsWith (++) (map (FieldWorkers.suppliedClosed types) everything)))
          library<-codeLibrary (if M.null forwards then [] else everything)
          stepped<-traverse (traverse (FieldWorkers.fieldWorkersClosed namespace types sole blocked forwards library supplied)) owned
          let results=concatMap M.toList (M.elems stepped)
              new=sum [n | (_,(_,n,_))<-results]
          if new==0 then finish types forwards owned made touched
          else rounds types namespace sole blocked (left-1) (M.fromList (concat [fs | (_,(_,_,fs))<-results]) `M.union` forwards)
            (M.map (M.map (\(f,_,_)->f)) stepped) (made+new) (touched `S.union` S.fromList [name | (name,(_,n,_))<-results,n>0])
    -- What reaches a parameter reaches the callee the parameter is passed to,
    -- when it is the shape the type always has.
    spread sole passes supplied=
      let more=M.fromListWith (++) [((g,j),[(m,pr)]) | ((f,i,n),(g,j,m))<-passes,(k,pr)<-M.findWithDefault [] (f,i) supplied,k==n,FieldWorkers.always sole pr]
          next=M.unionWith (\a b->nub (a++b)) supplied more
      in if next==supplied then supplied else spread sole passes next
    finish types forwards owned made touched
      | made==0=pure (M.map (const Nothing) inputs,0)
      | otherwise=do
          library<-codeLibrary (concatMap M.elems (M.elems owned))
          redirected<-traverse (traverse (FieldWorkers.redirectClosed types forwards library)) owned
          outputs<-M.traverseWithKey (\key defs->do
            let (_,p)=inputs M.! key
                changed=S.fromList [name | (name,(_,moved))<-M.toList defs,moved || name `S.member` touched]
            if S.null changed then pure Nothing else do
              let output=ClosedProgram (closedInput p) (closedLayouts p) (M.map fst defs `M.union` closedDefinitions p) (closedDecisions p) changed
              verifyLinkedStep output
              pure (Just output)) redirected
          pure (outputs,made)

verifyClosedProgram :: ClosedProgram -> Either String ()
verifyClosedProgram result=do
  verifyProgram input
  verifyClosedEntries result (closedDefinitions result) (verifyClosed (programTypes input))
  where input=closedInput result

-- A linked pass re-checks only what its producers do not already guarantee.
-- Every ClosedFunction arrives verified by the transform that built it
-- (mapClosed/rewriteClosed/closeFunctionWith), and the input program is
-- invariant across the pipeline and was checked by closeProgram. What
-- remains per pass: the cross-definition identity checks and, only for the
-- definitions the pass touched, the source interface and calling contracts.
verifyLinkedStep :: ClosedProgram -> Either String ()
verifyLinkedStep result=unless (S.null (closedTouched result)) (verifyClosedEntries result touched (const (pure ())))
  where touched=M.restrictKeys (closedDefinitions result) (closedTouched result)

verifyClosedEntries :: ClosedProgram -> M.Map String ClosedFunction
  -> (ClosedFunction -> Either String ()) -> Either String ()
verifyClosedEntries result selected verifyBody=do
  unless (M.keysSet definitions==M.keysSet source) (Left "typed pipeline: closed/source owner mismatch")
  unless (length labels==S.size (S.fromList labels)) (Left "typed pipeline: code label shared by definitions")
  unless (distinctBinderIds ids) (Left "typed pipeline: binder identity shared by definitions")
  mapM_ one (M.toList selected)
  where
    input=closedInput result;definitions=closedDefinitions result;source=programFunctions input
    entries f=closedRoot f:map codeAsFunction (M.elems (closedCode f))
    functions=concatMap entries (M.elems definitions)
    labels=map functionName functions
    ids=[binderId b | f<-functions,b<-functionParameters f++allBinders (functionBody f)]
    one (name,f)=do
      let expected=source M.! name;actual=closedRoot f
      unless (name==functionName actual && sameType (functionType expected) (functionType actual)
        && map binderId (functionParameters expected)==map binderId (functionParameters actual))
        (Left ("typed pipeline "++name++": changed root interface"))
      verifyBody f
      mapM_ (verifyProgramCalls input name . functionBody) (entries f)
