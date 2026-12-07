-- The explicit bridge from linked checked code interfaces to native emission.
-- Legacy transformations may still change erased bodies; they cannot copy a
-- checked private definition into a different artifact or invent its arity.
module Compiler.Native.Imports
  (CodeDeclarations,codeDeclarations,withRegions,CodeDeclaration,DeclarationContract(..),declarationHome,declarationSource,
   declarationContract,declarationArity,preservedCode,
   ReadyProgram,prepareEmission,prepareEmissionWithImports,prepareEmissionWithEntries,readyProgram,readySymbols,readyImports,readyTemplates,importArities) where
import Compiler.Native.Linked
import qualified Compiler.Native.Regions.Typed as Regions
import qualified Core.Region.Syntax as Region
import Core.Typed.Syntax (CodeId(..),CodeContract(..))
import Representation.Types (PhysicalEntry(..))
import Core.Syntax
import Codegen.Target.Common (SymbolPolicy,symbolPolicy)
import Control.Monad (unless,forM_)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data DeclarationContract=LanguageContract CodeContract | RegionContract Region.Contract deriving Show
data CodeDeclaration=CodeDeclaration ArtifactId String CodeId DeclarationContract
  deriving Show
declarationHome :: CodeDeclaration -> ArtifactId
declarationHome (CodeDeclaration home _ _ _)=home
declarationSource :: CodeDeclaration -> String
declarationSource (CodeDeclaration _ source _ _)=source
declarationContract :: CodeDeclaration -> DeclarationContract
declarationContract (CodeDeclaration _ _ _ contract)=contract
declarationArity :: CodeDeclaration -> Int
declarationArity entry=case declarationContract entry of
  LanguageContract c->length (contractCaptures c)+length (contractParameters c)
  RegionContract c->length (Region.contractParameters c)

data CodeDeclarations=CodeDeclarations (S.Set ArtifactId) (M.Map Name CodeDeclaration)
codeDeclarations :: LinkedProgram -> Either String CodeDeclarations
codeDeclarations linked=do
  let entries=[(name,CodeDeclaration home source code (LanguageContract contract))
        | (_,SymbolOwner home definition)<-M.toList (linkedSymbols linked),
          (source,code@(CodeId name),contract)<-case definition of
            PrivateDefinition source code contract->[(source,code,contract)]
            TypeInstanceDefinition source code _ contract->[(source,code,contract)]
            _->[]]
      catalog=M.fromList entries
  unless (length entries==M.size catalog) (Left "native declarations: ambiguous private code identity")
  pure (CodeDeclarations (M.keysSet (linkedArtifacts linked)) catalog)

-- Typed protocol helpers get the same home code/PAP authority as checked
-- language entries, while retaining their own internal (not source) sorts.
withRegions :: M.Map ArtifactId Regions.Program -> CodeDeclarations -> Either String CodeDeclarations
withRegions programs (CodeDeclarations artifacts catalog)=do
  unless (M.keysSet programs `S.isSubsetOf` artifacts) (Left "native declarations: region program has no artifact owner")
  let entries=[(name,CodeDeclaration home (Region.functionOwner (Regions.programFunctions p M.! name)) (CodeId name) (RegionContract contract))
        | (home,p)<-M.toList programs,(name,contract)<-M.toList (Regions.programHelpers p)]
      helpers=M.fromList entries
  unless (length entries==M.size helpers && S.null (M.keysSet helpers `S.intersection` M.keysSet catalog))
    (Left "native declarations: region helper identity collision")
  pure (CodeDeclarations artifacts (catalog `M.union` helpers))

-- These canonical labels must not be renamed into an importing caller. Only
-- compatibility helpers without checked code ownership still need that path.
preservedCode :: CodeDeclarations -> ArtifactId -> S.Set Name
preservedCode (CodeDeclarations _ catalog) home=M.keysSet (M.filter ((==home) . declarationHome) catalog)

data ReadyProgram=ReadyProgram Prog SymbolPolicy (M.Map Name CodeDeclaration) Prog
readyProgram :: ReadyProgram -> Prog
readyProgram (ReadyProgram p _ _ _)=p
readySymbols :: ReadyProgram -> SymbolPolicy
readySymbols (ReadyProgram _ symbols _ _)=symbols
readyImports :: ReadyProgram -> M.Map Name CodeDeclaration
readyImports (ReadyProgram _ _ imports _)=imports
readyTemplates :: ReadyProgram -> Prog
readyTemplates (ReadyProgram _ _ _ templates)=templates
importArities :: ReadyProgram -> M.Map Name Int
importArities=M.map declarationArity . readyImports

prepareEmission :: CodeDeclarations -> ArtifactId -> S.Set Name -> Prog -> Either String ReadyProgram
prepareEmission=prepareEmissionWithImports M.empty

-- Templates belong to the remaining erased transformations. Check their
-- calling/ownership boundary, without claiming to recover typed bodies from
-- that projection. Only reachable templates enter the backend's lookup context.
prepareEmissionWithImports :: Prog -> CodeDeclarations -> ArtifactId -> S.Set Name -> Prog -> Either String ReadyProgram
prepareEmissionWithImports = prepareEmissionWithEntries M.empty

-- The ARC entry plan records logical arity before flattening and the emitted
-- worker name and width. Other lowering paths preserve the checked signature.
prepareEmissionWithEntries :: M.Map Name PhysicalEntry -> Prog -> CodeDeclarations -> ArtifactId -> S.Set Name -> Prog -> Either String ReadyProgram
prepareEmissionWithEntries entries templates (CodeDeclarations artifacts catalog) here public input=do
  unless (here `S.member` artifacts) (bad "unknown emitting artifact")
  unless (public `S.isSubsetOf` M.keysSet input) (bad "export is absent after transformation")
  let local=M.filter ((==here) . declarationHome) catalog
      physical name entry=M.findWithDefault (PhysicalEntry (declarationArity entry) name (declarationArity entry)) name entries
      own=S.fromList [workerName (physical name entry) | (name,entry)<-M.toList local]
  unless (S.size own==M.size local) (bad "home private entries share a physical worker")
  forM_ (M.toList local) $ \(name,entry)->do
    let PhysicalEntry logical worker arity=physical name entry
    unless (artifacts==S.singleton here || (worker==name && arity==logical))
      (bad ("private worker ABI changed across separately linked artifacts: "++name))
    unless (logical==declarationArity entry) (bad ("private logical arity changed: "++name))
    case M.lookup worker input of
      Nothing->bad ("home private definition is absent after transformation: "++worker)
      Just (ps,_)->unless (length ps==arity) (bad ("private physical arity changed: "++worker))
  forM_ (M.keys (M.intersection (M.difference catalog local) input)) $ \name->
    bad ("private definition copied away from its home: "++name)
  forM_ (M.toList templates) $ \(name,(ps,_))->case M.lookup name catalog of
    Just entry | declarationHome entry/=here,length ps==declarationArity entry->pure ()
    _->bad ("template lacks an imported calling contract: "++name)
  let refs p=S.unions [references (S.fromList ps) body | (ps,body)<-M.elems p] S.\\ M.keysSet input
      reach seen pending
        | S.null pending=seen
        | otherwise=let wanted=pending `S.intersection` M.keysSet catalog
                        more=refs (M.restrictKeys templates wanted)
                    in reach (seen<>wanted) (more S.\\ (seen<>pending))
      imports=M.restrictKeys catalog (reach S.empty (refs input))
  unless (all ((/=here) . declarationHome) imports) (bad "unresolved home private reference")
  symbols<-symbolPolicy public (own S.\\ public)
  pure (ReadyProgram input symbols imports (M.restrictKeys templates (M.keysSet imports)))
  where
    bad why=Left ("native imports "++show here++": "++why)
    -- Scope-aware and linear in the erased tree, rather than constructing
    -- free-variable lists repeatedly along a deeply nested let spine.
    references bound body=go bound body S.empty
    go bound e found=case e of
      CVar n | n `S.notMember` bound->S.insert n found
      CApp a b->go bound a (go bound b found)
      CLam ps b->go (bound<>S.fromList ps) b found
      CLet n a b->go bound a (go (S.insert n bound) b found)
      CIf a b c->go bound a (go bound b (go bound c found))
      CMk _ _ xs->foldr (go bound) found xs
      CTagEq _ _ x->go bound x found
      CProj _ x->go bound x found
      _->found
