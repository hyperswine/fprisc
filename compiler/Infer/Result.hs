{-# LANGUAGE LambdaCase #-}
-- One inference run owns its program, reports, checked source facts and
-- elaboration decisions. Private fields keep the product's construction local;
-- public accessors do not permit record updates across checking runs.
module Infer.Result
  (InferenceResult, resultFromState, inferenceErrors, inferenceDiagnostics, inferenceWarnings, inferenceNotes,
   inferenceHoles, inferenceDivisions, inferenceLinearity, inferenceUses, inferenceTops, inferenceInterfaces,
   inferenceEvidence, inferenceElaborations, inferenceSchemes, inferencePatterns, inferenceConstructors, inferenceBinderNames, inferenceLayoutContracts,
   inferenceConstructorTraps, inferenceSignatures, inferenceStructures, inferenceDefaultingWork, PatternInfo(..), PatternSite(..), mapPatternTypesM, bindPattern) where
import Diagnostic.Syntax (Diagnostic,renderLegacyDiagnostic)
import Core.Syntax (Name)
import Core.Identity (BinderId)
import Frontend.Syntax (STop)
import Type.Syntax (Type, Scheme)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Ownership.Shape (LShape, Uses)
import Infer.State
import Infer.Elaboration (ElaborationFact (..), OpTarget (..))
import Source.Span (SourceOffset)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import qualified Infer.Evidence as E
import Compiler.VectorLayout (LayoutContract)
import Struct (Sigs,Structs)

data InferenceResult = Result
  { resultErrors :: [Diagnostic], resultWarnings :: [Diagnostic], resultNotes :: [(Name,String)], resultHoles :: [(String,String)],
    resultLinearity :: [(Name,([LShape],LShape))], resultTops :: [STop], resultInterfaces :: [(Name,Type)],
    resultEvidence :: Either String (Maybe E.Evidence), resultElaborations :: [ElaborationFact],
    resultSchemes :: M.Map Name Scheme, resultLayouts :: M.Map Name [Type],
    resultPatterns :: M.Map PatternSite PatternInfo, resultConstructors :: M.Map Name Scheme,
    resultBinderNames :: M.Map BinderId Name, resultLayoutContracts :: M.Map Name LayoutContract,
    resultConstructorTraps :: M.Map Name Int, resultSignatures :: Sigs, resultStructures :: Structs,
    resultDefaultingWork :: Int, resultUses :: Uses, resultDivisions :: [(Name, Maybe SourceOffset, Name)] }
resultFromState :: IEnv -> [STop] -> Either String (Maybe E.Evidence)
                -> [ElaborationFact] -> M.Map Name Scheme -> M.Map Name [Type] -> Sigs -> Structs -> Uses -> InferenceResult
resultFromState st tops proof sites schemes layouts sigs structs uses = Result
  { resultErrors=iErrs st, resultWarnings=iWarns st, resultNotes=iNotes st, resultHoles=iHolesP st,
    resultLinearity=iLinSigs st, resultTops=tops, resultInterfaces=iInterfaces st,
    resultEvidence=proof, resultElaborations=sites, resultSchemes=schemes, resultLayouts=layouts,
    resultPatterns=iPatterns st, resultConstructors=iConstructorSchemes st, resultBinderNames=iBinderTargets st,
    resultLayoutContracts=iLayoutContracts st,
    resultConstructorTraps=M.fromListWith min (S.toList (iHoledCons st)), resultSignatures=sigs, resultStructures=structs,
    resultDefaultingWork=iDefaultWork st, resultUses=uses,
    resultDivisions=[ (maybe "" id owner, elaborationOffset site, elaborationOperation site)
                    | site <- sites, elaborationSite site `IS.member` iDivisions st, integral (elaborationTarget site),
                      let owner = IM.findWithDefault Nothing (elaborationSite site) (iSiteOwners st) ] }
  where
    -- a float's division never traps, and a type's own operator states its
    -- own conditions; at a type parameter the type may be an integer
    integral = \case
      OpPrim p -> p `elem` ["/", "I32./", "I64./", "I32.mod", "I64.mod"]
      OpGlobal g -> g == "Int.mod"
      OpProj _ _ -> True
      _ -> False
-- operator sites numeric defaulting visited over the whole run (work, not output)
inferenceDefaultingWork :: InferenceResult -> Int
inferenceDefaultingWork = resultDefaultingWork
inferenceErrors :: InferenceResult -> [String]
inferenceErrors = map renderLegacyDiagnostic . resultErrors
inferenceDiagnostics :: InferenceResult -> [Diagnostic]
inferenceDiagnostics = resultErrors
-- non-fatal findings (today: refutable block lets, 0.18 warning before the 1.0 error)
inferenceWarnings :: InferenceResult -> [Diagnostic]
inferenceWarnings = resultWarnings
inferenceNotes :: InferenceResult -> [(Name,String)]
inferenceNotes = resultNotes
inferenceHoles :: InferenceResult -> [(String,String)]
inferenceHoles = resultHoles
-- the integer divisions the precondition pass marked as not proved
-- (Precond.openDivision): the function, where, and the operator
inferenceDivisions :: InferenceResult -> [(Name, Maybe SourceOffset, Name)]
inferenceDivisions = resultDivisions
inferenceLinearity :: InferenceResult -> [(Name,([LShape],LShape))]
inferenceLinearity = resultLinearity
-- what the linearity checker needs from types alone (Ownership.Shape.Uses)
inferenceUses :: InferenceResult -> Uses
inferenceUses = resultUses
inferenceTops :: InferenceResult -> [STop]
inferenceTops = resultTops
inferenceInterfaces :: InferenceResult -> [(Name,Type)]
inferenceInterfaces = resultInterfaces
inferenceEvidence :: InferenceResult -> Either String (Maybe E.Evidence)
inferenceEvidence = resultEvidence
inferenceElaborations :: InferenceResult -> [ElaborationFact]
inferenceElaborations = resultElaborations
inferenceSchemes :: InferenceResult -> M.Map Name Scheme
inferenceSchemes = resultSchemes
inferencePatterns :: InferenceResult -> M.Map PatternSite PatternInfo
inferencePatterns = resultPatterns
inferenceConstructors :: InferenceResult -> M.Map Name Scheme
inferenceConstructors = resultConstructors

inferenceBinderNames :: InferenceResult -> M.Map BinderId Name
inferenceBinderNames = resultBinderNames
inferenceLayoutContracts :: InferenceResult -> M.Map Name LayoutContract
inferenceLayoutContracts = resultLayoutContracts
inferenceConstructorTraps :: InferenceResult -> M.Map Name Int
inferenceConstructorTraps = resultConstructorTraps
inferenceSignatures :: InferenceResult -> Sigs
inferenceSignatures = resultSignatures
inferenceStructures :: InferenceResult -> Structs
inferenceStructures = resultStructures
