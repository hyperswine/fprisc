-- Intent: What inference carries from one definition to the next: `IEnv`, the
-- solver's state and everything it notes for later phases (operator sites, the types
-- of uses and functions, shapes for the linearity check), `ICtx`, what is in scope at
-- a point, and `IProf`, what a front end sets (its built-ins above all). A field that
-- only a later phase reads says so, since inference itself gives no hint of it.
--
-- Inference state/context ownership; no dependency on the inference engine.
module Infer.State
  ( Carrier (..),
    OperatorScope (..),
    TEnv,
    IEnv (..),
    I,
    IProf (..),
    ICtx (..), Capture(..),
    PatternSite (..),
    PatternInfo (..),
    extend,
    initialIEnv,
    mapPatternTypesM,
    bindPattern,
  )
where
import Frontend.Syntax (SPat)
import Core.Syntax (Name)
import Core.Identity (BinderId, ExprId, Namespace)
import Type.Syntax (Type, Row, Scheme)
import Ownership.Shape (LShape, Owners, noOwners)
import Struct (Sigs)
import Diagnostic.Syntax (Diagnostic)
import Source.Span (SourceOffset)
import Compiler.VectorLayout (LayoutContract)
import qualified Infer.Evidence as Evidence
import qualified Data.Map.Strict as M
import qualified Data.IntSet as IS
import qualified Data.IntMap.Strict as IM
import qualified Data.Set as S
import Control.Monad.State.Strict (State)

data Carrier = Carrier {carrierParameter :: Name, carrierSignature :: Name, carrierRecord :: !Type}
data OperatorScope = OperatorScope (Maybe Name) (M.Map Name Type)

type TEnv = M.Map Name Scheme

data Capture = Capture Name Type [Capture]

data IEnv = IEnv
  { iFresh :: !Int,
    iSub :: IM.IntMap Type, -- tvar solutions
    iRSub :: IM.IntMap Row, -- rowvar solutions
    iErrs :: [Diagnostic],
    iWarns :: [Diagnostic], -- warnings: reported, never fatal
    iNotes :: [(Name, String)], -- pretty-printed inferred schemes
    iDeferredDeclarations :: [(Name,Scheme,Type)],
    iHoles :: [(String, Type)], -- typed holes: ?name / ?? with site type
    iHolesP :: [(String, String)], -- same, pretty (zonked at end)
    iHoledCons :: S.Set (Name, Int), -- constructors with ?? fields: calls trap
    iNextSite :: !Int,
    iSites :: IM.IntMap (Name, Type), -- operator/layout sites awaiting resolution
    iPendingNumeric :: !IS.IntSet, -- arith/ordered-compare sites whose type may still be a bare variable
    iDefaultWork :: !Int, -- sites visited by numeric defaulting (a deterministic work counter)
    iSiteExpressions :: IM.IntMap ExprId,
    iSiteMarks :: IM.IntMap (Maybe SourceOffset), -- retain their diagnostic anchors
    iSiteOwners :: IM.IntMap (Maybe Name),
    iDivisions :: IS.IntSet, -- the sites the precondition pass left open (Precond.openDivision)
    -- polymorphic `==` (v1.0 semantics §5): sites whose operand type still
    -- holds type variables, by owner, and every instantiation of a global,
    -- so a call that fixes such a variable to a float-holding type is
    -- refused where it is made
    iEqNeeds :: [(Name, Type)],
    -- the same for str/print/interpolation at a type variable: the runtime's
    -- render is tid-directed as well, so a float reaching it crashes alike
    iStrNeeds :: [(Name, Type)],
    iTransfers :: [(Maybe Name, Maybe SourceOffset, Type, [Capture])],
    iEqInstances :: M.Map Name [(Maybe Name, Type, Maybe SourceOffset)],
    -- the same for constructors and generic local functions, and the type of
    -- every lambda and local function: the linearity checker reads them
    -- (sessionUses)
    iUses :: M.Map Name [(Maybe Name, Type, Maybe SourceOffset)],
    iFunctions :: M.Map (Maybe Name, (Maybe SourceOffset, Int, [Name])) [Type],
    -- the type of each clause of a definition with a signature, where iDefTypes
    -- does not have the definition's
    iClauseTypes :: M.Map Name [Type],
    iOwners :: Owners, -- the types that own something (Frontend.LinearTypes), for the linearity checker
    iCarriers :: IM.IntMap Carrier, -- carrier var -> (param, sig)
    iOperatorScopes :: IM.IntMap OperatorScope,
    iCarrierChoices :: IM.IntMap Carrier,
    iHere :: Maybe SourceOffset, -- innermost parser point, retained as data
    iCurrentOwner :: Maybe Name,
    iPairs :: IM.IntMap (Type, Type), -- operator sites whose operand types
                                     -- were NOT unified eagerly (both concrete,
                                     -- at least one user type): resolution may
                                     -- pick a two-typed operator global
    iVecPlans :: M.Map Name [Type], -- hidden layout requirements of native bindings
    iLocalLayoutSchemes :: M.Map Name Scheme,
    iLocalLayoutBindings :: M.Map Name BinderId,
    iLayoutContracts :: M.Map Name LayoutContract,
    iVecRefs :: IM.IntMap [Type], -- requirements instantiated at each reference
    iVecOwners :: IM.IntMap Name,
    iDefTypes :: M.Map Name Type,
    iInterfaces :: [(Name, Type)], -- zonked checked types for interface identity
    iEvidenceBuilder :: Maybe Evidence.Builder,
    iPatterns :: M.Map PatternSite PatternInfo,
    iBinderTargets :: M.Map BinderId Name,
    iConstructorSchemes :: M.Map Name Scheme,
    iTypeConstructors :: M.Map Name [Type], -- each nominal type's constructor types, for the print guard
    iTopNames :: S.Set Name, -- every top-level definition, for spelling suggestions only
    iLinSigs :: [(Name, ([LShape], LShape))] -- INFERRED linearity shapes
      -- per user bind (zonked types -> LShape): the linearity checker
      -- consumes these for functions WITHOUT an explicit sig, closing
      -- the audited hole where an unannotated function (main included)
      -- could double-use a Vec because liSigs only knew declared TSigs
  }

type I = State IEnv

data IProf = IProf
  { ipBuiltins :: TEnv, -- the profile's primitive surface
    ipTopEvals :: Bool, -- infer + rewrite `> expr.` tops (HostedBytecode;
                        -- the AOT driver handles TEval itself)
    ipPathStr :: Bool, -- @Path literals type as String (HostedBytecode;
                       -- AOT expands them structurally before inference)
    ipVectorLayouts :: Bool, -- raw-bit native elements need static output layouts
    ipMat4 :: Bool -- Mat4/Vec4 `*` elaboration -- only where the prelude
                    -- defines mulMM/mulMV (the AOT tiers)
  }

data ICtx = ICtx
  { icEnv :: TEnv, -- values in scope
    icCons :: TEnv, -- constructor schemes (for patterns)
    icSigs :: Sigs,
    icProf :: IProf,
    icBound :: S.Set Name,
    icLocalIds :: M.Map Name BinderId,
    icOwner :: Maybe Name,
    icEvidence :: M.Map Name Name,
    icCaptures :: M.Map Name [Capture],
    icRecursiveSignatures :: TEnv, -- published interfaces behind this SCC's provisional calls
    -- How many arguments the enclosing call gives after this expression, when
    -- this expression is the callee of that call (`f a` inside `f a b c` has 2).
    -- Zero anywhere else. Only the extra-argument message reads it.
    icArgsOutside :: Int
  }

extend :: TEnv -> ICtx -> ICtx
extend e c = c {icCaptures = M.difference (icCaptures c) e, icEnv = M.union e (icEnv c), icBound = M.keysSet e `S.union` icBound c, icEvidence = foldr M.delete (icEvidence c) (M.keys e)}


initialIEnv :: Maybe Namespace -> IEnv
initialIEnv capture = IEnv
  { iFresh=0, iSub=IM.empty, iRSub=IM.empty, iErrs=[], iWarns=[], iNotes=[],
    iHoles=[], iHolesP=[], iHoledCons=S.empty, iNextSite=0,
    iSites=IM.empty, iPendingNumeric=IS.empty, iDefaultWork=0, iSiteExpressions=IM.empty, iSiteMarks=IM.empty, iCarriers=IM.empty,
    iHere=Nothing, iCurrentOwner=Nothing, iSiteOwners=IM.empty, iDivisions=IS.empty, iEqNeeds=[], iStrNeeds=[], iTransfers=[], iEqInstances=M.empty, iUses=M.empty, iFunctions=M.empty, iClauseTypes=M.empty, iOwners=noOwners, iPairs=IM.empty, iVecPlans=M.empty,
    iVecRefs=IM.empty, iVecOwners=IM.empty, iDefTypes=M.empty,
    iLocalLayoutSchemes=M.empty, iLocalLayoutBindings=M.empty, iLayoutContracts=M.empty,
    iOperatorScopes=IM.empty, iCarrierChoices=IM.empty,
    iInterfaces=[], iEvidenceBuilder=Evidence.emptyBuilder <$> capture,
    iDeferredDeclarations=[], iLinSigs=[], iPatterns=M.empty, iBinderTargets=M.empty, iConstructorSchemes=M.empty, iTypeConstructors=M.empty, iTopNames=S.empty }

-- Pattern derivation sites (formerly Infer.Pattern)
data PatternSite = ParameterOf String Int Int | GuardOf String Int Int
                 | ArmOf ExprId Int | BindingOf ExprId Int | LocalOf ExprId Int
  deriving (Eq,Ord,Show)
data PatternInfo = PatternInfo
  { matchedSource :: SPat, matchedType :: !Type,
    matchedChildren :: [PatternInfo], matchedBindings :: M.Map String BinderId } deriving (Show)
mapPatternTypesM :: Monad m => (Type -> m Type) -> PatternInfo -> m PatternInfo
mapPatternTypesM solve (PatternInfo p t cs bs) = (\t' cs' -> PatternInfo p t' cs' bs) <$> solve t <*> traverse (mapPatternTypesM solve) cs
bindPattern :: M.Map String BinderId -> PatternInfo -> PatternInfo
bindPattern bs (PatternInfo p t cs _) = PatternInfo p t (map (bindPattern bs) cs) bs
