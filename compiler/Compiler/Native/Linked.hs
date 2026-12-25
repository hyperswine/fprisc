-- Linked native inputs retain their checked owners until an explicit erased
-- projection. Constructor stubs may be visible in several inputs, but exactly
-- one artifact emits each symbol. Private code keeps its source owner/contract.
module Compiler.Native.Linked
  (ArtifactId(..),NativeArtifact,artifact,artifactId,artifactCore,artifactExports,artifactElided,
   LinkedProgram,linkArtifacts,specializeLinked,specializeLinkedWithDecisions,inlineLinked,inlineLinkedWithDecisions,planVectorReadsLinked,normalizeLinked,caseKnownLinked,mapLookupsLinked,localProductsLinked,localPacksLinked,resolveKnownLinked,fuseLinked,fuseListLinkedWithHelpers,trmcLinked,fieldWorkersLinked,ownedMapsLinked,ownedListsLinked,unusedCodeLinked,productReturnsLinked,variantReturnsLinked,reuseLinked,callRegionsLinked,linkedArtifacts,linkedSymbols,SymbolKey(..),SymbolOwner(..),Definition(..)) where
import Compiler.Native.Core
import Compiler.DataLayout
import Core.Typed.Program
import Core.Typed.Pipeline
import Core.Typed.Close
import Core.Typed.Contract (sameContract)
import Core.Typed.Callback (CallbackMode(..))
import Core.Typed.Fusion (FusionNote)
import Core.Typed.Syntax
import Core.Typed.Verify (instanceOf)
import Core.Typed.MapLookups (stdMapHashes,mapTypesOf,mapValueName,scanFunction,originalOfMap)
import Core.Typed.Walk (allBinders,mapChildrenM)
import Reuse.Analysis (poolResettersWith)
import Core.Identity
import Type.Syntax
import Control.Monad (unless,forM_)
import Data.Functor.Const (Const(..))
import Data.List (intercalate)
import Data.Maybe (listToMaybe)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data ArtifactId=RootArtifact | PreludeArtifact String | DependencyArtifact String
  deriving (Eq,Ord,Show)
data NativeArtifact=NativeArtifact ArtifactId (S.Set String) (S.Set String) NativeCore
artifactId :: NativeArtifact -> ArtifactId
artifactId (NativeArtifact k _ _ _)=k
artifactExports :: NativeArtifact -> S.Set String
artifactExports (NativeArtifact _ ns _ _)=ns
artifactElided :: NativeArtifact -> S.Set String
artifactElided (NativeArtifact _ _ ns _)=ns
artifactCore :: NativeArtifact -> NativeCore
artifactCore (NativeArtifact _ _ _ p)=p

data Definition=SourceDefinition String Scheme Int
  | PrivateDefinition String CodeId CodeContract
  | TypeInstanceDefinition String CodeId Scheme CodeContract
  deriving Show
data SymbolKey=ExportedSymbol String | ArtifactSymbol ArtifactId String deriving (Eq,Ord,Show)
data SymbolOwner=SymbolOwner {symbolArtifact :: ArtifactId,symbolDefinition :: Definition}
  deriving Show
data LinkedProgram=LinkedProgram (M.Map ArtifactId NativeArtifact) (M.Map SymbolKey SymbolOwner)
linkedArtifacts :: LinkedProgram -> M.Map ArtifactId NativeArtifact
linkedArtifacts (LinkedProgram as _)=as
linkedSymbols :: LinkedProgram -> M.Map SymbolKey SymbolOwner
linkedSymbols (LinkedProgram _ ns)=ns

artifact :: ArtifactId -> S.Set String -> S.Set String -> NativeCore -> Either String NativeArtifact
artifact key exports elided core=do
  -- NativeCore is opaque and already verifies its closed graph before
  -- publication. Check only the new artifact boundary here.
  unless (exports `S.isSubsetOf` emitted) (bad "export lacks an emitted definition")
  -- Only layout-owned constructor stubs can be suppressed. Arbitrarily
  -- eliding a source or private function would discard its semantic owner.
  unless (elided `S.isSubsetOf` M.keysSet (constructorLayouts (closedLayouts closed))
    && (elided `S.intersection` M.keysSet (nativeProgram core)) `S.isSubsetOf` nativeConstructors core)
    (bad "elision lacks generated constructor authority")
  pure (NativeArtifact key exports elided core)
  where
    closed=nativeClosed core
    emitted=M.keysSet (nativeProgram core) S.\\ elided
    bad why=Left ("native artifact "++show key++": "++why)

linkArtifacts :: [NativeArtifact] -> Either String LinkedProgram
linkArtifacts inputs=do
  unless (length inputs==M.size artifacts) (bad "duplicate artifact identity")
  forM_ inputs $ \a->do
    unless (programNamespace (source a)==namespace) (bad "artifacts have different checking namespaces")
    unless (constructorLayouts (layouts a)==constructorLayouts common
      && shapeLayouts (layouts a)==shapeLayouts common) (bad "artifacts disagree on layout authority")
  definitions<-concat <$> mapM entries inputs
  let symbols=M.fromList definitions
      typeInstances=M.fromListWith (++) [(name,[(home,published,contract)])
        | (ArtifactSymbol home name,SymbolOwner _ (TypeInstanceDefinition _ _ published contract))<-M.toList symbols]
      privateNames=S.fromList [name | ArtifactSymbol _ name<-M.keys symbols]
      privateContracts=M.fromListWith (++) [(k,[c]) | SymbolOwner _ (PrivateDefinition _ k c)<-M.elems symbols]
  -- Name the symbol and its artifacts: a program that redefines a prelude
  -- definition (`not`, `parseInt`) lands here.
  case M.toList (M.filter ((>1) . length) (M.fromListWith (++) [(k,[symbolArtifact o]) | (k,o)<-definitions])) of
    []->pure ()
    dupes->bad ("symbol has more than one emitting artifact: "++intercalate ", "
      [symbolName k++" ("++intercalate " and " (map artifactName (reverse owners))++")" | (k,owners)<-dupes]
      ++"; a program may not redefine a prelude or imported definition")
  unless (distinctBinderIds identities) (bad "binder identity shared by artifacts")
  -- An elided constructor must actually have an owner in this image.
  unless (elisions `S.isSubsetOf` S.fromList [name | ExportedSymbol name<-M.keys symbols]) (bad "elided definition has no emitting owner")
  forM_ inputs $ \a->do
    checkReferences symbols typeInstances privateNames a
    forM_ (owned a) $ \(caller,f)->forM_ (M.toList (closedImports f)) $ \(key@(CodeId name),contract)->
      case M.findWithDefault [] key privateContracts of
        [published] | sameContract contract published->pure ()
        _->bad ("imported private contract disagrees with its home at "++name++" imported by "++caller)
  pure (LinkedProgram artifacts symbols)
  where
    bad why=Left ("native link: "++why)
    symbolName (ExportedSymbol n)=n
    symbolName (ArtifactSymbol _ n)=n
    artifactName RootArtifact="the program"
    artifactName (PreludeArtifact _)="the prelude"
    artifactName (DependencyArtifact h)="unit "++take 12 h
    artifacts=M.fromList [(artifactId a,a) | a<-inputs]
    source=closedInput . nativeClosed . artifactCore
    layouts=closedLayouts . nativeClosed . artifactCore
    namespace=case inputs of a:_->programNamespace (source a);[]->Namespace "empty"
    common=case inputs of a:_->layouts a;[]->Layouts M.empty M.empty M.empty
    owned a=M.toList (M.withoutKeys (closedDefinitions (nativeClosed (artifactCore a))) (artifactElided a))
    emitted a=M.withoutKeys (nativeDefinitions (artifactCore a)) (artifactElided a)
    functions a=map checkedFunction (M.elems (emitted a))
    identities=[binderId b | a<-inputs,f<-functions a,b<-functionParameters f++allBinders (functionBody f)]
    entries a=mapM symbol (M.toList (emitted a))
      where
        symbol (name,entry)=do
          let owner=checkedOwner entry
              k=CodeId name
              key=if name `S.member` artifactExports a then ExportedSymbol name else ArtifactSymbol (artifactId a) name
          definition<-if name==owner then pure (sourceDefinition (nativeTypeInstances (artifactCore a)) a (source a) name (checkedFunction entry))
            else case M.lookup k (checkedContracts entry) of
              Just contract->pure (PrivateDefinition owner k contract)
              Nothing->bad ("generated entry lacks its checked calling contract: "++name)
          pure (key,SymbolOwner (artifactId a) definition)
    sourceDefinition instances a p name fn
      | name `S.notMember` artifactExports a,
        Just original<-M.lookup name instances =
          let code=CodeFunction (CodeId name) ClosureCode [] (functionParameters fn) (functionBody fn)
          in TypeInstanceDefinition original (CodeId name) (programSchemas p M.! name) (codeContract code)
      | otherwise = SourceDefinition name (programSchemas p M.! name) (length (functionParameters fn))
    elisions=S.unions [artifactElided a `S.intersection` M.keysSet (nativeProgram (artifactCore a)) | a<-inputs]
    references e=(case exprNode e of Var (Global name _)->S.singleton name;_->S.empty)
      <>getConst (mapChildrenM (Const . references) e)
    equivalent a@(Forall _ _ at) b@(Forall _ _ bt)=instanceOf a bt && instanceOf b at
    checkReferences symbols typeInstances privateNames a=forM_ (S.toList (S.unions (map (references . functionBody) (functions a)))) $ \name->
      case M.lookup (ArtifactSymbol (artifactId a) name) symbols of
        Just _->pure ()
        Nothing->external symbols typeInstances privateNames a name
    external symbols typeInstances privateNames a name=case M.lookup (ExportedSymbol name) symbols of
        Just (SymbolOwner home definition) | home/=artifactId a->do
          let provider=artifacts M.! home
          unless (name `S.member` artifactExports provider) (bad ("cross-artifact reference to private symbol "++name))
          case definition of
            SourceDefinition _ published arity->do
              case M.lookup name (programSchemas (source a)) of
                Just declared | equivalent published declared->pure ()
                _->bad ("imported calling scheme disagrees at "++name)
              unless (M.lookup name (programArities (source a))==Just arity)
                (bad ("imported physical arity disagrees at "++name))
            PrivateDefinition {}->bad ("private code needs an explicit imported declaration: "++name)
            TypeInstanceDefinition {}->bad ("private type instance cannot be a public source entry: "++name)
        Just _->pure ()
        Nothing->case M.lookup name typeInstances of
          Just [(home,published,contract)] | home/=artifactId a->do
            let declaration=M.lookup name (nativeTypeInstanceDeclarations (artifactCore a))
            unless (maybe False (equivalent published . fst) declaration)
              (bad ("imported type-instance scheme disagrees at "++name))
            unless (fmap snd declaration==Just (length (contractParameters contract)))
              (bad ("imported type-instance arity disagrees at "++name))
          _ | M.member name (nativeTypeInstances (artifactCore a))->
                bad ("type instance has no unique emitting home: "++name)
            | otherwise->unless (name `S.notMember` privateNames)
                (bad ("cross-artifact reference to private symbol "++name))

-- Re-link after cloning so every new entry receives its emitting owner and
-- every imported original code reference is checked against its actual home.
specializeLinked :: CallbackMode -> LinkedProgram -> Either String LinkedProgram
specializeLinked=specializeLinkedWithDecisions False
specializeLinkedWithDecisions :: Bool -> CallbackMode -> LinkedProgram -> Either String LinkedProgram
specializeLinkedWithDecisions _ PreserveCallbacks p=pure p
specializeLinkedWithDecisions reporting mode p=do
  let as=linkedArtifacts p
  cores<-specializeNativeProgramsWithDecisions reporting mode (M.map (\a->(artifactElided a,artifactCore a)) as)
  changed<-M.traverseWithKey (\key a->artifact key (artifactExports a) (artifactElided a) (cores M.! key)) as
  linkArtifacts (M.elems changed)

-- Link visibility, not a spelling heuristic, governs imported templates.
-- rounds, the node budget at an ordinary call site, the budget inside a loop
inlineLinked :: Int -> Int -> Int -> LinkedProgram -> Either String LinkedProgram
inlineLinked=inlineLinkedWithDecisions False
inlineLinkedWithDecisions :: Bool -> Int -> Int -> Int -> LinkedProgram -> Either String LinkedProgram
inlineLinkedWithDecisions reporting rounds limit loopLimit p=do
  let inputs=M.mapWithKey (\key a->(S.fromList [name | (ArtifactSymbol home name,_)<-M.toList (linkedSymbols p),home/=key],artifactElided a,artifactCore a)) (linkedArtifacts p)
  changed<-inlineNativeProgramsWithDecisions reporting rounds limit loopLimit inputs
  artifacts<-M.traverseWithKey (\key a->artifact key (artifactExports a) (artifactElided a) (changed M.! key)) (linkedArtifacts p)
  linkArtifacts (M.elems artifacts)

planVectorReadsLinked :: LinkedProgram -> Either String LinkedProgram
planVectorReadsLinked p=do
  changed<-mapM (\a->do
    core<-planNativeVectorReads (artifactElided a) (artifactCore a)
    artifact (artifactId a) (artifactExports a) (artifactElided a) core) (M.elems (linkedArtifacts p))
  linkArtifacts changed

normalizeLinked :: LinkedProgram -> Either String LinkedProgram
normalizeLinked p=do
  changed<-mapM (\a->do
    core<-normalizeNative (artifactElided a) (artifactCore a)
    artifact (artifactId a) (artifactExports a) (artifactElided a) core) (M.elems (linkedArtifacts p))
  linkArtifacts changed

caseKnownLinked :: LinkedProgram -> Either String LinkedProgram
caseKnownLinked p=do
  stepped<-mapM (\a->do
    core<-caseKnownNative (artifactElided a) (artifactCore a)
    case core of
      Nothing->pure (a,False)
      Just c->(\x->(x,True)) <$> artifact (artifactId a) (artifactExports a) (artifactElided a) c) (M.elems (linkedArtifacts p))
  if any snd stepped then linkArtifacts (map fst stepped) else pure p

-- Lookups by a known comparator (Core.Typed.MapLookups). std/sortedmap is known
-- by its definitions in the image. Each artifact's candidates are read
-- from its own code (std/sortedmap's own definitions aside), as the erased pass
-- read each unit's: the maps an artifact builds are the ones its lookups
-- most likely see. The number of calls that got the test.
mapLookupsLinked :: LinkedProgram -> Either String (LinkedProgram,Int)
mapLookupsLinked p=do
  let as=M.elems (linkedArtifacts p)
      closed a=nativeClosed (artifactCore a)
      owned a=M.withoutKeys (closedDefinitions (closed a)) (artifactElided a)
      hashes=stdMapHashes (S.unions (map (M.keysSet . owned) as))
      -- the image's schemes and arities, read where they are declared
      mapTypes=mapTypesOf hashes [programSchemas (closedInput (closed a)) | a<-as]
      arityOf g=listToMaybe [n | a<-as,Just n<-[M.lookup g (nativeArities (artifactCore a))]]
      values=M.unions [M.map functionBody (M.filterWithKey (\n _->mapValueName hashes n) (programFunctions (closedInput (closed a)))) | a<-as]
      bodies f=functionBody (closedRoot f):map codeBody (M.elems (closedCode f))
      -- one walk per function: the artifact's candidates by rank, and the
      -- functions that name a walker
      scanned a=let found=[(name,scanFunction hashes mapTypes arityOf values (bodies f))
                            | (name,f)<-M.toList (owned a),not (originalOfMap hashes name)]
                in ([M.unions [r | (_,(r,_,_))<-found],M.unions [r | (_,(_,r,_))<-found]],
                    S.fromList [name | (name,(_,_,True))<-found])
  if S.null hashes then pure (p,0) else do
    stepped<-mapM (\a->do
      let (ranks,callers)=scanned a
      core<-if all M.null ranks || S.null callers then pure Nothing
        else mapLookupsNative hashes ranks callers (artifactElided a) (artifactCore a)
      case core of
        Nothing->pure (a,0)
        Just (c,n)->(\x->(x,n)) <$> artifact (artifactId a) (artifactExports a) (artifactElided a) c) as
    let n=sum (map snd stepped)
    if n>0 then (\q->(q,n)) <$> linkArtifacts (map fst stepped) else pure (p,0)

-- A tuple or record built only to be taken apart gets a local per field
-- (Core.Typed.LocalProducts); `copied`: the widths whose cheap trees are
-- copied per field.
localProductsLinked :: (Int -> Bool) -> LinkedProgram -> Either String (LinkedProgram,Int)
localProductsLinked copied p=do
  stepped<-mapM (\a->do
    core<-localProductsNative copied (artifactElided a) (artifactCore a)
    case core of
      Nothing->pure (a,False)
      Just c->(\x->(x,True)) <$> artifact (artifactId a) (artifactExports a) (artifactElided a) c) (M.elems (linkedArtifacts p))
  let n=length (filter snd stepped)
  if n>0 then (\q->(q,n)) <$> linkArtifacts (map fst stepped) else pure (p,0)

-- Local packs, the last stage (Core.Typed.LocalProducts.localPacksClosed):
-- `packed`, the widths whose cheap trees answer their fields in registers.
localPacksLinked :: (Int -> Bool) -> LinkedProgram -> Either String (LinkedProgram,Int)
localPacksLinked packed p=do
  stepped<-mapM (\a->do
    core<-localPacksNative packed (artifactElided a) (artifactCore a)
    case core of
      Nothing->pure (a,False)
      Just c->(\x->(x,True)) <$> artifact (artifactId a) (artifactExports a) (artifactElided a) c) (M.elems (linkedArtifacts p))
  let n=length (filter snd stepped)
  if n>0 then (\q->(q,n)) <$> linkArtifacts (map fst stepped) else pure (p,0)

resolveKnownLinked :: LinkedProgram -> Either String LinkedProgram
resolveKnownLinked p=do
  -- a global is a function when its linked definition takes parameters
  let linked=M.unions [nativeArities (artifactCore a) | a<-M.elems (linkedArtifacts p)]
  stepped<-mapM (\a->do
    core<-resolveKnownNative linked (artifactElided a) (artifactCore a)
    case core of
      Nothing->pure (a,False)
      Just c->(\x->(x,True)) <$> artifact (artifactId a) (artifactExports a) (artifactElided a) c) (M.elems (linkedArtifacts p))
  if any snd stepped then linkArtifacts (map fst stepped) else pure p

fuseListLinkedWithHelpers :: Bool -> Bool -> LinkedProgram -> Either String (LinkedProgram,[FusionNote])
fuseListLinkedWithHelpers reporting helpers p=do
  let inputs=M.mapWithKey (\key a->(S.fromList [name | (ArtifactSymbol home name,_)<-M.toList (linkedSymbols p),home/=key],artifactElided a,artifactCore a)) (linkedArtifacts p)
  changed<-fuseListNativeProgramsWithHelpers reporting helpers inputs
  artifacts<-M.traverseWithKey (\key a->artifact key (artifactExports a) (artifactElided a) (fst (changed M.! key))) (linkedArtifacts p)
  output<-linkArtifacts (M.elems artifacts)
  pure (output,concatMap snd (M.elems changed))

-- `known`: a function where an append was built gets the case of known
-- constructor after TRMC (Core.Typed.CaseKnown.caseKnownAfterTrmcClosed)
trmcLinked :: Bool -> LinkedProgram -> Either String (LinkedProgram,[String])
trmcLinked known p=do
  changed<-trmcNativePrograms known (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  artifacts<-M.traverseWithKey (\key a->artifact key (artifactExports a) (artifactElided a) (fst (changed M.! key))) (linkedArtifacts p)
  output<-linkArtifacts (M.elems artifacts)
  pure (output,["# trmc: loops="++show (sum [l | (_, (l,_))<-M.elems changed])++" appends="++show (sum [a | (_, (_,a))<-M.elems changed])])

fieldWorkersLinked :: LinkedProgram -> Either String (LinkedProgram,[String])
fieldWorkersLinked p=do
  (changed,made)<-fieldWorkersNativePrograms (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  if made==0 then pure (p,[]) else do
    artifacts<-M.traverseWithKey (\key a->case M.findWithDefault Nothing key changed of
      Nothing->pure a
      Just core->artifact key (artifactExports a) (artifactElided a) core) (linkedArtifacts p)
    output<-linkArtifacts (M.elems artifacts)
    pure (output,["# typed field workers: "++show made])

-- `planned`: the functions of the planned loop regions, whose loops get no twin
productReturnsLinked :: S.Set String -> Int -> LinkedProgram -> Either String (LinkedProgram,[String])
productReturnsLinked planned most p=do
  (changed,made)<-productReturnsNativePrograms planned most (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  if made==0 then pure (p,[]) else do
    artifacts<-M.traverseWithKey (\key a->case M.findWithDefault Nothing key changed of
      Nothing->pure a
      Just core->artifact key (artifactExports a) (artifactElided a) core) (linkedArtifacts p)
    output<-linkArtifacts (M.elems artifacts)
    pure (output,["# typed product returns: "++show made])

-- Private code that no function of the image reaches any more. `kept`: the
-- functions that a region plan names. The count is the entries it drops.
unusedCodeLinked :: S.Set String -> LinkedProgram -> Either String (LinkedProgram,Int)
unusedCodeLinked kept p=do
  (changed,dropped)<-unusedCodeNativePrograms kept (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  if dropped==0 then pure (p,0) else do
    artifacts<-M.traverseWithKey (\key a->case M.findWithDefault Nothing key changed of
      Nothing->pure a
      Just core->artifact key (artifactExports a) (artifactElided a) core) (linkedArtifacts p)
    output<-linkArtifacts (M.elems artifacts)
    pure (output,dropped)

-- Variant returns, the last stage: a function that answers a small sum
-- answers its discriminant and fields in registers to the cases that read
-- them. `planned`: the functions of the planned loop regions.
variantReturnsLinked :: S.Set String -> Int -> LinkedProgram -> Either String (LinkedProgram,[String])
variantReturnsLinked planned most p=do
  (changed,made)<-variantReturnsNativePrograms planned most (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  if made==0 then pure (p,[]) else do
    artifacts<-M.traverseWithKey (\key a->case M.findWithDefault Nothing key changed of
      Nothing->pure a
      Just core->artifact key (artifactExports a) (artifactElided a) core) (linkedArtifacts p)
    output<-linkArtifacts (M.elems artifacts)
    pure (output,["# typed variant returns: "++show made])

-- Constructor reuse in the checked code of every artifact. `planned`: the
-- functions of the planned loops, which reset the pool once the plan is
-- settled. The functions that reach a reset are read from the erased
-- projection of the whole image (Reuse.Analysis.poolResetters); a name two
-- artifacts define counts as one that resets.
reuseLinked :: (Int -> Bool) -> S.Set String -> LinkedProgram -> Either String (LinkedProgram,[String])
reuseLinked scalarized planned p=do
  let programs=map (nativeProgram . artifactCore) (M.elems (linkedArtifacts p))
      shared=M.keysSet (M.filter null (M.unionsWith (\a b->if a==b then a else Nothing) (map (M.map Just) programs)))
      resetting=poolResettersWith (planned `S.union` shared) (M.unions programs)
  (changed,made,notes)<-reuseNativePrograms scalarized resetting (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  if made==0 then pure (p,notes) else do
    artifacts<-M.traverseWithKey (\key a->case M.findWithDefault Nothing key changed of
      Nothing->pure a
      Just core->artifact key (artifactExports a) (artifactElided a) core) (linkedArtifacts p)
    output<-linkArtifacts (M.elems artifacts)
    pure (output,("# typed constructor reuse: "++show made):notes)

-- The call regions of a region plan, written into the checked code of each
-- artifact: per artifact, the arities the plan read, caller -> callees under
-- a region, and the functions of the planned loops (left as they are).
callRegionsLinked :: (ArtifactId -> (M.Map String Int,M.Map String (S.Set String),S.Set String)) -> LinkedProgram -> Either String LinkedProgram
callRegionsLinked planned p=do
  changed<-M.traverseWithKey (\key a->let (arities,targets,members)=planned key
    in callRegionsNative arities targets members (artifactElided a) (artifactCore a)) (linkedArtifacts p)
  if all (maybe True (const False)) (M.elems changed) then pure p else do
    artifacts<-M.traverseWithKey (\key a->case changed M.! key of
      Nothing->pure a
      Just core->artifact key (artifactExports a) (artifactElided a) core) (linkedArtifacts p)
    linkArtifacts (M.elems artifacts)

fuseLinked :: LinkedProgram -> Either String (LinkedProgram,[FusionNote])
fuseLinked p=do
  changed<-fuseNativePrograms (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  artifacts<-M.traverseWithKey (\key a->artifact key (artifactExports a) (artifactElided a) (fst (changed M.! key))) (linkedArtifacts p)
  output<-linkArtifacts (M.elems artifacts)
  pure (output,concatMap snd (M.elems changed))

-- Owned lists: a list a loop maps over and hands to its next turn is
-- written in place by twins of the loop and of the map.
ownedListsLinked :: LinkedProgram -> Either String (LinkedProgram,[String])
ownedListsLinked p=do
  (changed,made,notes)<-ownedListsNativePrograms (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  if made==0 then pure (p,notes) else do
    artifacts<-M.traverseWithKey (\key a->case M.findWithDefault Nothing key changed of
      Nothing->pure a
      Just core->artifact key (artifactExports a) (artifactElided a) core) (linkedArtifacts p)
    output<-linkArtifacts (M.elems artifacts)
    pure (output,notes)

-- Owned maps: std/sortedmap threaded from an empty map through a loop is written
-- in place by twins of the loop and of the walkers it calls.
ownedMapsLinked :: LinkedProgram -> Either String (LinkedProgram,[String])
ownedMapsLinked p=do
  (changed,made,notes)<-ownedMapsNativePrograms (M.map (\a->(artifactElided a,artifactCore a)) (linkedArtifacts p))
  if made==0 then pure (p,notes) else do
    artifacts<-M.traverseWithKey (\key a->case M.findWithDefault Nothing key changed of
      Nothing->pure a
      Just core->artifact key (artifactExports a) (artifactElided a) core) (linkedArtifacts p)
    output<-linkArtifacts (M.elems artifacts)
    pure (output,notes)
