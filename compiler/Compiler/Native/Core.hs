{-# LANGUAGE FlexibleContexts #-}
-- The native erasure boundary. Checked semantic programs remain owned
-- through layout/closing; only this adapter publishes erased Core downstream.
module Compiler.Native.Core
  (NativeCore,compileSelection,compileSelectionBase,compileSelectionArc,compileSelectionTypeSpecializedKeepingEntries,specializeNativeWith,specializeNativeProgramsWithDecisions,inlineNativePrograms,inlineNativeProgramsWithDecisions,planNativeVectorReads,normalizeNative,caseKnownNative,mapLookupsNative,localProductsNative,localPacksNative,resolveKnownNative,nativeArities,fuseNativePrograms,fuseListNativeProgramsWithHelpers,trmcNativePrograms,fieldWorkersNativePrograms,ownedMapsNativePrograms,ownedListsNativePrograms,unusedCodeNativePrograms,productReturnsNativePrograms,variantReturnsNativePrograms,reuseNativePrograms,callRegionsNative,nativeProgram,nativeProgramWith,nativeJoins,nativeClosed,nativeConstructors,nativeTypeSpecNotes,nativeTypeInstances,arcProjection,
   CheckedDefinition,nativeDefinitions,checkedOwner,checkedFunction,checkedContracts,withErasureLayout,nativeTypeInstanceDeclarations) where
import qualified Compiler.Native.TypeLayout as Layout
import Core.Opt.Representation (Requirements,separateRequirements,applyRequirements)
import Representation.Contract (Rep)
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
import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Type.Syntax (Type,Scheme)

-- Each ARC row keeps one executable body with the proof attached to that
-- exact row. Incremental replacement moves or drops the pair together.
type ErasedEntry = ([Name],Core)
data Projection = Plain Prog | WithRequirements Bool (M.Map Name (ErasedEntry,Maybe Requirements))

ordinary :: Projection -> Prog
ordinary (Plain p)=p
ordinary (WithRequirements _ entries)=M.map fst entries

projectionNames :: Projection -> S.Set Name
projectionNames (Plain p)=M.keysSet p
projectionNames (WithRequirements _ entries)=M.keysSet entries

arcProjection :: NativeCore -> Either String (Bool,(Rep -> Bool) -> Prog)
arcProjection NativeCore{nativeProjection=WithRequirements uniform entries}=Right (uniform,projectEntries)
  where
    projectEntries keep=M.map (\(entry,requirements)->case requirements of
      Nothing->entry
      Just req->fmap (applyRequirements keep req) entry) entries
arcProjection _=Left "native ARC: checked projection lacks representation evidence"

data NativeCore=NativeCore
  { nativeClosed :: ClosedProgram,
    nativeProjection :: Projection,
    nativeConstructors :: S.Set Name,
    nativeTypeSpecNotes :: [(Name,String)],
    typeInstanceCatalog :: M.Map Name (Name,Scheme,Int),
    nativeDefinitions :: M.Map Name CheckedDefinition
  }

nativeProgram :: NativeCore -> Prog
nativeProgram=ordinary . nativeProjection
-- | The erased program over again, with an annotation applied where each checked
-- expression erases. For an analysis that needs types `nativeProgram` has lost:
-- its copy is its own, and a definition is erased only when it is asked for.
nativeProgramWith :: (T.TypeContext -> T.Expr -> Core -> Core) -> NativeCore -> Prog
nativeProgramWith annotation native=Lazy.mapWithKey (\name entry->either error id (eraseDefinitionWith annotate closed name entry)) (nativeDefinitions native)
  where
    closed=nativeClosed native
    annotate=annotation (programTypes (closedInput closed))
nativeJoins :: NativeCore -> S.Set Name
nativeJoins = M.keysSet . M.filter checkedJoin . nativeDefinitions
-- Local instances and declarations share the checked catalog with imports.
nativeTypeInstances :: NativeCore -> M.Map Name Name
nativeTypeInstances=M.map (\(origin,_,_)->origin) . typeInstanceCatalog
nativeTypeInstanceDeclarations :: NativeCore -> M.Map Name (Scheme, Int)
nativeTypeInstanceDeclarations=M.map (\(_,schema,arity)->(schema,arity)) . typeInstanceCatalog

inheritTypeInstances :: M.Map Name (Name, Scheme, Int) -> NativeCore -> NativeCore
inheritTypeInstances available core=core {typeInstanceCatalog=typeInstanceCatalog core `M.union` available}

-- A flattened checked entry retains its language owner and complete code
-- context. Consumers do not assemble body/owner/contract tuples themselves.
data CheckedDefinition=CheckedDefinition
  { checkedOwner :: Name,
    checkedFunction :: T.Function,
    checkedContracts :: M.Map T.CodeId T.CodeContract,
    checkedJoin :: Bool
  }
checkedEntries :: M.Map Name ClosedFunction -> M.Map Name CheckedDefinition
checkedEntries = M.fromList . concatMap entries . M.toList
  where
    entries (owner,f)=entry False (closedRoot f):map generated (M.elems (closedCode f))
      where
        contracts=closedContracts f
        generated code=entry (T.codeKind code==T.JoinCode) (T.codeAsFunction code)
        entry isJoin fn=(T.functionName fn,CheckedDefinition owner fn contracts isJoin)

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

compileSelectionWith :: Maybe Bool -> Maybe (S.Set Name -> Program -> Either String (Program, [(Name, String)], M.Map Name Name)) -> CallbackMode -> Layouts -> SourceSelection -> Either String NativeCore
compileSelectionWith evidence specialization mode layouts selected=do
  let retained=selectionConstructors selected
  (input,notes,typeInstances)<-case specialization of
    Nothing->pure (selectionProgram selected,[],M.empty)
    Just specialize->specialize retained (selectionProgram selected)
  closed<-closeProgram mode layouts input
  let entries=checkedEntries (closedDefinitions closed)
  output<-project evidence closed entries
  unless (all (noLambda . snd) (M.elems (ordinary output))) (Left "native Core: implicit lambda remains at erasure boundary")
  let instances=M.mapWithKey (\name origin->(origin,programSchemas input M.! name,programArities input M.! name)) typeInstances
  pure (NativeCore closed output (selectionConstructors selected) notes instances entries)

specializeNativeWith :: CallbackMode -> [NativeCore] -> NativeCore -> Either String NativeCore
specializeNativeWith PreserveCallbacks _ input=pure input
specializeNativeWith mode providers native=do
  specialized<-specializeProgramWith mode (map nativeClosed providers) (nativeClosed native)
  inheritTypeInstances (M.unions (map typeInstanceCatalog providers)) <$> replaceClosed specialized native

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

-- Nothing where all code is in use.
unusedCodeNativePrograms :: Ord key => S.Set String -> M.Map key (S.Set String,NativeCore) -> Either String (M.Map key (Maybe NativeCore),Int)
unusedCodeNativePrograms kept inputs=do
  (stepped,dropped)<-unusedCodePrograms kept (M.map (\(elided,core)->(elided,nativeClosed core)) inputs)
  outputs<-replaceChangedPrograms inputs stepped
  pure (outputs,dropped)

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
replaceClosed specialized native=do
  let previous=nativeProjection native
      owners=closedDefinitions specialized
      touched=closedTouched specialized
      changed=checkedEntries (M.restrictKeys owners touched)
      keep entry=let owner=checkedOwner entry in M.member owner owners && S.notMember owner touched
      unchanged=M.filter keep (nativeDefinitions native)
      entries=changed `M.union` unchanged
      combine new old=new `M.union` M.restrictKeys old (M.keysSet unchanged)
  checkedAfter<-case previous of
    Plain old->Plain . (`combine` old) <$> eraseDefinitionsWith (const id) specialized changed
    WithRequirements uniform old->WithRequirements uniform . (`combine` old) <$> eraseRequirements uniform specialized changed
  unless (projectionNames checkedAfter == M.keysSet entries)
    (Left "native Core: checked and erased entry sets differ")
  pure native {nativeClosed=specialized,nativeDefinitions=entries,nativeProjection=checkedAfter}

project :: Maybe Bool -> ClosedProgram -> M.Map Name CheckedDefinition -> Either String Projection
project Nothing closed entries=Plain <$> eraseDefinitionsWith (const id) closed entries
project (Just uniform) closed entries=WithRequirements uniform <$> eraseRequirements uniform closed entries

eraseRequirements :: Bool -> ClosedProgram -> M.Map Name CheckedDefinition -> Either String (M.Map Name (ErasedEntry, Maybe Requirements))
eraseRequirements uniform closed entries=M.map separate <$> eraseDefinitionsWith annotate closed entries
  where separate (params,expr)=case separateRequirements expr of
          (plain,requirements)->requirements `seq` ((params,plain),requirements)
        annotate e=case Layout.localRequirement uniform (T.exprType e) of
          Nothing->id
          Just rep->CRequireRep rep

eraseDefinitionsWith :: (T.Expr -> Core -> Core) -> ClosedProgram -> M.Map Name CheckedDefinition -> Either String Prog
eraseDefinitionsWith annotation closed=M.traverseWithKey (eraseDefinitionWith annotation closed)

-- ClosedProgram's producers already verify every changed graph. Erasure
-- checks each expression/interface through eraseFunctionWith below.
eraseDefinitionWith :: (T.Expr -> Core -> Core) -> ClosedProgram -> Name -> CheckedDefinition -> Either String ErasedEntry
eraseDefinitionWith annotation closed name entry=
  withErasureLayout closed prefix "native Core: erasure manufactured an implicit join"
    S.empty (T.functionParameters fn) (T.functionBody fn) $ \layout ->
      eraseFunctionAnnotated annotation (checkedContracts entry) types layout fn
  where
    types=programTypes (closedInput closed)
    fn=checkedFunction entry
    prefix="$typed.erase."++show (length name)++"."++name++"."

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
    layout=Layout fresh constructor (shapeLayouts layouts) (\_ _ _->lift (Left implicitJoin)) (storedFields layouts)

noLambda :: Core -> Bool
noLambda e=case e of
  CLam _ _->False
  CApp a b->noLambda a && noLambda b
  CLet _ a b->noLambda a && noLambda b
  CIf a b c->all noLambda [a,b,c]
  CMk _ _ xs->all noLambda xs
  CTagEq _ _ x->noLambda x
  CProj _ x->noLambda x
  _->True
