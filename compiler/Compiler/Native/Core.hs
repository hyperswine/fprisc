{-# LANGUAGE FlexibleContexts #-}
-- The native erasure boundary. Checked semantic programs remain owned
-- through layout/closing; only this adapter publishes erased Core downstream.
module Compiler.Native.Core
  (NativeCore,compileSelection,compileSelectionBase,compileSelectionArc,compileSelectionTypeSpecializedKeepingEntries,specializeNativeWith,specializeNativeProgramsWithDecisions,inlineNativePrograms,inlineNativeProgramsWithDecisions,planNativeVectorReads,normalizeNative,caseKnownNative,mapLookupsNative,localProductsNative,localPacksNative,resolveKnownNative,nativeArities,fuseNativePrograms,fuseListNativeProgramsWithHelpers,trmcNativePrograms,fieldWorkersNativePrograms,ownedMapsNativePrograms,ownedListsNativePrograms,productReturnsNativePrograms,variantReturnsNativePrograms,reuseNativePrograms,callRegionsNative,nativeProgram,nativeJoins,nativeClosed,nativeConstructors,nativeTypeSpecNotes,nativeTypeInstances,arcProjection,
   CheckedDefinition,nativeDefinitions,checkedOwner,checkedFunction,checkedContracts,withErasureLayout,nativeTypeInstanceDeclarations) where
import qualified Compiler.Native.TypeLayout as Layout
import Core.Opt.Representation (filterRequirements)
import qualified Core.Typed.Syntax as T
import Core.Typed.Program
import Core.Typed.Pipeline
import Core.Typed.Close
import Core.Typed.Callback (CallbackMode(..))
import qualified Core.Typed.Callback as Callback
import qualified Core.Typed.BaseTransport as BaseTransport
import qualified Core.Typed.Carrier as Carrier
import Core.Typed.Parametric (Catalog)
import qualified Core.Typed.Monomorphize as Monomorphize
import Core.Typed.Fusion (FusionNote)
import Core.Typed.Erase
import Core.Typed.Walk (allBinders)
import Core.Identity (freshLocalName)
import Core.Region.Flow (references)
import Core.Syntax
import qualified Type.Syntax as Calling
import Compiler.DataLayout
import Frontend.Desugar.Typed
import Control.Monad.State.Strict
import Control.Monad (unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Type.Syntax (Type,Scheme)

-- An ARC entry keeps its per-occurrence requirements alongside the ordinary
-- view derived from that same erasure. Other profiles need only one view.
data Projection=Plain Prog | WithRequirements Bool Prog Prog

ordinary :: Projection -> Prog
ordinary (Plain p)=p
ordinary (WithRequirements _ p _)=p

arcProjection :: NativeCore -> Either String (Bool,Prog)
arcProjection (NativeCore _ (WithRequirements uniform _ program) _ _ _)=Right (uniform,program)
arcProjection _=Left "native ARC: checked projection lacks representation evidence"

data NativeCore=NativeCore ClosedProgram Projection (S.Set String) [(String,String)] (M.Map String (String,Scheme,Int))
nativeProgram (NativeCore _ p _ _ _)=ordinary p
nativeJoins native=S.fromList [name | f<-M.elems (closedDefinitions (nativeClosed native)),
  c<-M.elems (closedCode f), T.codeKind c==T.JoinCode, let T.CodeId name=T.codeId c]
nativeClosed (NativeCore p _ _ _ _)=p
nativeConstructors (NativeCore _ _ ns _ _)=ns
nativeTypeSpecNotes (NativeCore _ _ _ notes _)=notes
-- Includes local instances and declarations from the shared checked catalog.
-- Transformations must not discard imported provenance:
-- otherwise a lost home could be mistaken for an undeclared runtime external.
nativeTypeInstances=M.map (\(origin,_,_)->origin) . typeInstanceCatalog
nativeTypeInstanceDeclarations=M.map (\(_,schema,arity)->(schema,arity)) . typeInstanceCatalog
typeInstanceCatalog (NativeCore _ _ _ _ instances)=instances

inheritTypeInstances available (NativeCore closed p ns notes instances)=
  NativeCore closed p ns notes (instances `M.union` available)

-- A flattened checked entry retains its language owner and complete code
-- context. Consumers do not assemble body/owner/contract tuples themselves.
data CheckedDefinition=CheckedDefinition Name T.Function (M.Map T.CodeId T.CodeContract)
checkedOwner (CheckedDefinition owner _ _)=owner
checkedFunction (CheckedDefinition _ function _)=function
checkedContracts (CheckedDefinition _ _ contracts)=contracts
nativeDefinitions :: NativeCore -> M.Map Name CheckedDefinition
nativeDefinitions = M.fromList . checkedEntries . closedDefinitions . nativeClosed

checkedEntries :: M.Map Name ClosedFunction -> [(Name, CheckedDefinition)]
checkedEntries definitions = concatMap entries (M.toList definitions)
  where
    entries (owner,f)=entry (closedRoot f):map (entry . T.codeAsFunction) (M.elems (closedCode f))
      where
        contracts=closedContracts f
        entry fn=(T.functionName fn,CheckedDefinition owner fn contracts)

compileSelection :: CallbackMode -> Layouts -> SourceSelection -> Either String NativeCore
compileSelection=compileSelectionWith Nothing Nothing

compileSelectionArc :: Bool -> Maybe (S.Set String) -> CallbackMode -> Layouts -> SourceSelection -> Either String NativeCore
compileSelectionArc uniform pinned=compileSelectionWith (Just uniform) (Monomorphize.monomorphizeWithOrigins <$> pinned)

-- Separately emitted units keep their complete original entry set. Private
-- checked instances may be added, but callers in other units, function values
-- and dynamic entries continue to enter through the original tagged contract.
-- Instance identities still depend only on the source name and complete type.
-- The consumer selects only types that its representation lowering can use.
compileSelectionTypeSpecializedKeepingEntries :: (Type -> Bool) -> S.Set String -> CallbackMode -> Layouts -> SourceSelection -> Either String NativeCore
compileSelectionTypeSpecializedKeepingEntries admitted pinned=compileSelectionWith Nothing (Just (Monomorphize.monomorphizeKeepingEntriesWithOrigins admitted pinned))

compileSelectionBase :: Maybe (String,Catalog) -> Bool -> S.Set String -> CallbackMode -> Layouts -> SourceSelection -> Either String NativeCore
compileSelectionBase catalog reporting pinned=compileSelectionWith Nothing (Just specialize)
  where
    specialize retained input=do
      (carried,notes,origins)<-case catalog of
        Nothing->pure (input,[],M.empty)
        Just (home,evidence)->Carrier.specializeCarriers reporting home evidence pinned input
      (output,more,instances)<-BaseTransport.specializeTransport reporting pinned retained carried
      pure (output,notes++more,origins `M.union` instances)

compileSelectionWith evidence specialization mode layouts selected=do
  let retained=selectionConstructors selected
  (input,notes,typeInstances)<-case specialization of
    Nothing->pure (selectionProgram selected,[],M.empty)
    Just specialize->specialize retained (selectionProgram selected)
  closed<-closeProgram mode layouts input
  output<-project evidence closed (M.keys (closedDefinitions closed))
  unless (all (noLambda . snd) (M.elems (ordinary output))) (Left "native Core: implicit lambda remains at erasure boundary")
  let instances=M.mapWithKey (\name origin->(origin,programSchemas input M.! name,programArities input M.! name)) typeInstances
  pure (NativeCore closed output (selectionConstructors selected) notes instances)

specializeNativeWith :: CallbackMode -> [NativeCore] -> NativeCore -> Either String NativeCore
specializeNativeWith PreserveCallbacks _ input=pure input
specializeNativeWith mode providers (NativeCore closed p constructors notes typeInstances)=do
  specialized<-specializeProgramWith mode (map nativeClosed providers) closed
  inheritTypeInstances (M.unions (map typeInstanceCatalog providers)) <$> replaceClosed specialized (NativeCore closed p constructors notes typeInstances)

specializeNativeProgramsWithDecisions :: Ord key => Bool -> CallbackMode -> M.Map key (S.Set String,NativeCore) -> Either String (M.Map key NativeCore)
specializeNativeProgramsWithDecisions reporting mode inputs=do
  changed<-specializeProgramsWithDecisions reporting mode (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  let available=M.unions [typeInstanceCatalog c | (_,c)<-M.elems inputs]
  M.traverseWithKey (\key (_,core)->inheritTypeInstances available
    <$> replaceClosed (changed M.! key) core) inputs

inlineNativePrograms :: Ord key => Int -> Int -> Int -> M.Map key (S.Set String,S.Set String,NativeCore) -> Either String (M.Map key NativeCore)
inlineNativePrograms=inlineNativeProgramsWithDecisions False
inlineNativeProgramsWithDecisions :: Ord key => Bool -> Int -> Int -> Int -> M.Map key (S.Set String,S.Set String,NativeCore) -> Either String (M.Map key NativeCore)
inlineNativeProgramsWithDecisions reporting rounds limit loopLimit inputs=do
  changed<-inlineProgramsWithDecisions reporting rounds limit loopLimit (M.map (\(forbidden,elided,core)->(forbidden,elided,nativeClosed core)) inputs)
  let available=M.unions [typeInstanceCatalog c | (_,_,c)<-M.elems inputs]
  M.traverseWithKey (\key (_,_,core)->inheritTypeInstances available
    <$> replaceClosed (changed M.! key) core) inputs

planNativeVectorReads :: S.Set String -> NativeCore -> Either String NativeCore
planNativeVectorReads elided input=planVectorReads elided (nativeClosed input) >>= (`replaceClosed` input)

normalizeNative :: S.Set String -> NativeCore -> Either String NativeCore
normalizeNative elided input=normalizeProgram elided (nativeClosed input) >>= (`replaceClosed` input)

-- Nothing when the pass resolved no case, so the product is kept as is.
caseKnownNative :: S.Set String -> NativeCore -> Either String (Maybe NativeCore)
caseKnownNative elided input=do
  stepped<-caseKnownProgram elided (nativeClosed input)
  if S.null (closedTouched stepped) then pure Nothing else Just <$> replaceClosed stepped input

-- Nothing when no lookup got the test (Core.Typed.MapLookups); else the
-- number that did.
mapLookupsNative :: S.Set String -> [M.Map String Scheme] -> S.Set String -> S.Set String -> NativeCore -> Either String (Maybe (NativeCore,Int))
mapLookupsNative hashes candidates callers elided input=do
  (stepped,n)<-mapLookupsProgram hashes candidates callers elided (nativeClosed input)
  if S.null (closedTouched stepped) then pure Nothing else (\c->Just (c,n)) <$> replaceClosed stepped input

-- Nothing when no local product was taken apart.
localProductsNative :: (Int -> Bool) -> S.Set String -> NativeCore -> Either String (Maybe NativeCore)
localProductsNative copied elided input=do
  stepped<-localProductsProgram copied elided (nativeClosed input)
  if S.null (closedTouched stepped) then pure Nothing else Just <$> replaceClosed stepped input

-- Nothing when no local was packed.
localPacksNative :: (Int -> Bool) -> S.Set String -> NativeCore -> Either String (Maybe NativeCore)
localPacksNative packed elided input=do
  stepped<-localPacksProgram packed elided (nativeClosed input)
  if S.null (closedTouched stepped) then pure Nothing else Just <$> replaceClosed stepped input

nativeArities :: NativeCore -> M.Map String Int
nativeArities=closedArities . nativeClosed

-- Nothing when the pass resolved no call.
resolveKnownNative :: M.Map String Int -> S.Set String -> NativeCore -> Either String (Maybe NativeCore)
resolveKnownNative builtins elided input=do
  stepped<-resolveKnownProgram builtins elided (nativeClosed input)
  if S.null (closedTouched stepped) then pure Nothing else Just <$> replaceClosed stepped input

fuseListNativeProgramsWithHelpers :: Ord key => Bool -> Bool -> M.Map key (S.Set String,S.Set String,NativeCore) -> Either String (M.Map key (NativeCore,[FusionNote]))
fuseListNativeProgramsWithHelpers reporting helpers inputs=do
  changed<-fuseListProgramsWithHelpers reporting helpers (M.map (\(forbidden,elided,core)->(forbidden,elided,nativeClosed core)) inputs)
  let available=M.unions [typeInstanceCatalog c | (_,_,c)<-M.elems inputs]
  M.traverseWithKey (\key (_,_,core)->do
    let (closed,notes)=changed M.! key
    result<-inheritTypeInstances available <$> replaceClosed closed core
    pure (result,notes)) inputs

-- `known`: the case of known constructor after an append (trmcPrograms)
trmcNativePrograms :: Ord key => Bool -> M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (NativeCore,(Int,Int)))
trmcNativePrograms known inputs=do
  changed<-trmcPrograms known (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  M.traverseWithKey (\key (_,core)->do
    let (closed,notes)=changed M.! key
    result<-replaceClosed closed core
    pure (result,notes)) inputs

-- Nothing when no worker was made.
fieldWorkersNativePrograms :: Ord key => M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (Maybe NativeCore),Int)
fieldWorkersNativePrograms inputs=do
  (stepped,made)<-fieldWorkersPrograms (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  outputs<-replaceChangedPrograms inputs stepped
  pure (outputs,made)

-- Nothing when no call took a region.
callRegionsNative :: M.Map String Int -> M.Map String (S.Set String) -> S.Set String -> S.Set String -> NativeCore -> Either String (Maybe NativeCore)
callRegionsNative arities targets members elided input=do
  stepped<-callRegionsProgram arities targets members elided (nativeClosed input)
  traverse (`replaceClosed` input) stepped

-- Nothing when no product is built over a cell.
ownedMapsNativePrograms :: Ord key => M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (Maybe NativeCore),Int,[String])
ownedMapsNativePrograms inputs=do
  (stepped,made,notes)<-ownedMapsPrograms (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  outputs<-replaceChangedPrograms inputs stepped
  pure (outputs,made,notes)

ownedListsNativePrograms :: Ord key => M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (Maybe NativeCore),Int,[String])
ownedListsNativePrograms inputs=do
  (stepped,made,notes)<-ownedListsPrograms (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  outputs<-replaceChangedPrograms inputs stepped
  pure (outputs,made,notes)

reuseNativePrograms :: Ord key => (Int -> Bool) -> S.Set String -> M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (Maybe NativeCore),Int,[String])
reuseNativePrograms scalarized resetting inputs=do
  (stepped,made,notes)<-reusePrograms scalarized resetting (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  outputs<-replaceChangedPrograms inputs stepped
  pure (outputs,made,notes)

-- Nothing when no twin was made.
productReturnsNativePrograms :: Ord key => S.Set String -> Int -> M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (Maybe NativeCore),Int)
productReturnsNativePrograms planned most inputs=do
  (stepped,made)<-productReturnsPrograms planned most (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  outputs<-replaceChangedPrograms inputs stepped
  pure (outputs,made)

-- Nothing when no twin was made.
variantReturnsNativePrograms :: Ord key => S.Set String -> Int -> M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (Maybe NativeCore),Int)
variantReturnsNativePrograms planned most inputs=do
  (stepped,made)<-variantReturnsPrograms planned most (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  outputs<-replaceChangedPrograms inputs stepped
  pure (outputs,made)

fuseNativePrograms :: Ord key => M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (NativeCore,[FusionNote]))
fuseNativePrograms inputs=do
  changed<-fusePrograms (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  let available=M.unions [typeInstanceCatalog c | (_,c)<-M.elems inputs]
  M.traverseWithKey (\key (_,core)->do
    let (closed,notes)=changed M.! key
    result<-inheritTypeInstances available <$> replaceClosed closed core
    pure (result,notes)) inputs

-- Keep the artifact keys, including those for which the linked pass
-- produced no replacement. Only changed programs need a new projection.
replaceChangedPrograms :: Ord key => M.Map key (S.Set String,NativeCore)
  -> M.Map key (Maybe ClosedProgram) -> Either String (M.Map key (Maybe NativeCore))
replaceChangedPrograms inputs changed = M.traverseWithKey replace inputs
  where
    replace key (_,core) = traverse (`replaceClosed` core) (M.findWithDefault Nothing key changed)

replaceClosed :: ClosedProgram -> NativeCore -> Either String NativeCore
replaceClosed specialized (NativeCore closed p constructors notes typeInstances)=do
  let checkedNames=M.keysSet (closedDefinitions closed)<>
        S.fromList [name | f<-M.elems (closedDefinitions closed),T.CodeId name<-M.keys (closedCode f)]
      newDefinitions=closedDefinitions specialized
      touched=closedTouched specialized `S.intersection` M.keysSet newDefinitions
      -- Erased entries of untouched definitions carry over from the previous
      -- program; per-definition fresh supplies make a partial erase identical.
      kept=S.fromList [label | (name,f)<-M.toList newDefinitions,S.notMember name touched,
        label<-name:[n | T.CodeId n<-M.keys (closedCode f)]]
  let combine changed previous=changed `M.union` M.restrictKeys previous kept
      owners=S.toList touched
  checkedAfter<-case p of
    Plain previous->Plain . (`combine` previous) <$> eraseDefinitionsWith (const id) specialized owners
    WithRequirements uniform previous requirements->do
      changed<-eraseRequirements uniform specialized owners
      pure (WithRequirements uniform (combine (filterRequirements (const False) changed) previous) (combine changed requirements))
  unless (S.null (M.keysSet (ordinary p) S.\\ checkedNames)) (Left "native Core: erased entry without a checked owner")
  pure (NativeCore specialized checkedAfter constructors notes typeInstances)

project Nothing closed owners=Plain <$> eraseDefinitionsWith (const id) closed owners
project (Just uniform) closed owners=do
  requirements<-eraseRequirements uniform closed owners
  pure (WithRequirements uniform (filterRequirements (const False) requirements) requirements)

eraseRequirements uniform=eraseDefinitionsWith annotate
  where annotate e=case Layout.localRequirement uniform (T.exprType e) of
          Nothing->id
          Just rep->CRequireRep rep

eraseDefinitionsWith annotation closed owners=do
  -- ClosedProgram's producers already verify every changed graph. Erasure
  -- checks each expression/interface through eraseFunctionWith below.
  outputs<-mapM one functions
  pure (M.fromList outputs)
  where
    input=closedInput closed;types=programTypes input
    functions=checkedEntries (M.restrictKeys (closedDefinitions closed) (S.fromList owners))
    one (name,entry)=do
      let fn=checkedFunction entry
          prefix="$typed.erase."++show (length name)++"."++name++"."
      body<-withErasureLayout closed prefix "native Core: erasure manufactured an implicit join"
        S.empty (T.functionParameters fn) (T.functionBody fn) $ \layout ->
          eraseFunctionAnnotated annotation (checkedContracts entry) types layout fn
      pure (name,body)

-- A closed graph has already lifted its joins. Ordinary emission, region
-- emission and the logical proof need the same physical layouts and hygiene.
-- The proof keeps its own fresh namespace and independently checks its result.
withErasureLayout :: ClosedProgram -> String -> String -> S.Set Name ->
  [T.Binder] -> T.Expr -> (Layout (StateT Int (Either String)) ->
  StateT Int (Either String) (Either String a)) -> Either String a
withErasureLayout closed prefix implicitJoin extra parameters body erase =
  evalStateT (erase layout) 0 >>= id
  where
    layouts=closedLayouts closed
    reserved=M.keysSet (programSchemas (closedInput closed))<>references body<>extra
      <>S.fromList (map T.binderName (parameters++allBinders body))
    fresh stem=freshLocalName (prefix++stem++".") (`S.member` reserved) (state (\n->(n,n+1)))
    constructor n=case M.lookup n (constructorLayouts layouts) of
      Just c->Just c
      Nothing->wideTup n
    layout=Layout fresh constructor (shapeLayouts layouts) (\_ _ _->lift (Left implicitJoin)) (i64Fields layouts)

noLambda e=case e of
  CLam _ _->False
  CApp a b->noLambda a && noLambda b
  CLet _ a b->noLambda a && noLambda b
  CIf a b c->all noLambda [a,b,c]
  CMk _ _ xs->all noLambda xs
  CTagEq _ _ x->noLambda x
  CProj _ x->noLambda x
  _->True
