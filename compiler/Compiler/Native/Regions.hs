-- Owned checked interfaces, scoped analysis projections and derived cost
-- equations reach region placement together. Erased helper rewriting remains
-- explicit; no consumer re-infers types from its generated bodies.
module Compiler.Native.Regions
  (Program,prepare,programNative,programCore,programInterfaces,Context,context,typeInstanceMeasures,
   Options(..),Analysis,analysisProgram,analysisCosts,Result,resultNative,place,placePrograms,bypass,
   Plan,planPrograms,planCallTargets,planMembers,planArities,settle,
   resultProgram,resultProgramWith,resultPlacedNames,resultNotes,resultGenerated,resultAnalysis,resultTyped,resultGroups,resultProductParameters) where
import qualified Compiler.Native.Core as Native
import qualified Compiler.Native.Regions.Typed as Typed
import qualified Core.Typed.Syntax as T
import Core.Typed.Pipeline
import Compiler.DataLayout
import Core.Typed.Program (programNamespace,programTypes)
import Core.Identity
import Core.Syntax hiding (Prog)
import qualified Core.Syntax as C
import Core.Region.Interface
import qualified Core.Region.CallSites as Sites
import qualified Core.Region.Types as Region
import Core.Opt.ProductParameters
import Core.Analysis (sameFunction)
import qualified ReceiveTurns as Turns
import qualified Cost
import Safety (Measure(..))
import Control.Monad (unless,foldM,forM_)
import Data.List (foldl')
import qualified Data.Map.Lazy as Lazy
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Program=Program Native.NativeCore Namespace Layouts Region.ValueModel (M.Map Name Interface) C.Prog (S.Set Name)
programNative :: Program -> Native.NativeCore
programNative (Program native _ _ _ _ _ _)=native
programCore :: Program -> C.Prog
programCore (Program _ _ _ _ _ p _)=p
programInterfaces :: Program -> M.Map Name Interface
programInterfaces (Program _ _ _ _ fs _ _)=fs

prepare :: Native.NativeCore -> Either String Program
prepare native=do
  let closed=Native.nativeClosed native
      source=closedInput closed
      p=Native.nativeProgram native
      interfaces=closedInterfaces closed
  unless (M.keysSet p == M.keysSet interfaces) (Left "region input: definitions and checked owners differ")
  model<-Region.valueModel (programTypes source)
  mapM_ (\(name,f)->case M.lookup name p of
    Just (ps,_) | length ps==interfaceArity f->case interfaceParameters f of
      Just bs->unless (ps==map T.binderName bs) (Left ("region input: binder/erasure identity mismatch at "++name))
      Nothing->pure ()
    _->Left ("region input: physical interface mismatch at "++name)) (M.toList interfaces)
  pure (Program native (programNamespace source) (closedLayouts closed) model interfaces p (Native.nativeJoins native))

data Analysis=Analysis C.Prog (M.Map Name (Cost.CostEq,Cost.CostEq))
analysisProgram :: Analysis -> C.Prog
analysisProgram (Analysis p _)=p
analysisCosts :: Analysis -> M.Map Name (Cost.CostEq,Cost.CostEq)
analysisCosts (Analysis _ costs)=costs
data Context=Context Program (M.Map Name Measure) Analysis
context :: M.Map Name Measure -> Program -> Context
context measures source=Context source measures (derive measures (programCore source))
-- Type instances substitute annotations and rename calls without changing
-- parameter positions or source descent. Use the transformation's explicit
-- origin map, never a name suffix, to carry verified measures into costing.
-- This is explicit preparation for a consumer that enabled instantiation.
-- Ordinary Base callers must not force an unused whole-program checked view
-- merely to discover that no type-instance measures need to be added.
typeInstanceMeasures :: M.Map Name Measure -> [Program] -> M.Map Name Measure
typeInstanceMeasures measures programs
  -- With no verified measures there is nothing to inherit. In particular,
  -- do not force a lazy whole-program context merely to discover no clones.
  | M.null measures=measures
  | otherwise=foldl' addProgram measures programs
  where
    addProgram known p=M.foldlWithKey' (inherit p) known (Native.nativeTypeInstances (programNative p))
    inherit p known name origin
      | M.notMember name known,Just m<-M.lookup origin measures,
        Just (ps,_)<-M.lookup name (programCore p),length ps==length (mParams m)=
          M.insert name (m {mFn=name}) known
      | otherwise=known
derive :: M.Map Name Measure -> C.Prog -> Analysis
derive measures p=Analysis p (Cost.costProgram measures M.empty p)
-- receiveLoops: receive loops take the loop form; False keeps the
-- $receiveLoop trampoline (tests use it; the driver passes True everywhere
-- since 2026-11-09: QOS Portable images own their heap, and the native
-- plane's process images were never built as QOS app targets)
-- rawFloats: a float is its bits in the word (64-bit targets), so float arithmetic allocates nothing
data Options=Options {loopRegions :: Bool,callRegions :: Bool,receiveLoops :: Bool,persistentLoop :: Maybe String,rawFloats :: Bool} deriving (Eq,Show)
data Result=Bypassed Program | Placed Program Analysis Turns.Rewrite Typed.Program C.Prog
-- The typed program the result was placed from (typed lowering census).
resultNative :: Result -> Native.NativeCore
resultNative (Bypassed p)=programNative p
resultNative (Placed p _ _ _ _)=programNative p
resultProgram :: Result -> C.Prog
resultProgram (Bypassed p)=programCore p
resultProgram (Placed _ _ _ _ projection)=projection
-- | The same program erased again under an annotation (Native.nativeProgramWith).
resultProgramWith :: (T.TypeContext -> T.Expr -> Core -> Core) -> Result -> C.Prog
resultProgramWith annotation result=case result of
  Bypassed p->originals p
  Placed p _ _ typed _->Lazy.map (either error id)
    (Typed.emitDefinitions (annotation (types p)) (originals p) typed)
  where
    originals=Native.nativeProgramWith annotation . programNative
    types=programTypes . closedInput . Native.nativeClosed . programNative
-- the definitions region placement rewrote (P2 typed lowering, slice 2:
-- these keep the erased lowering)
resultPlacedNames :: Result -> S.Set Name
resultPlacedNames (Bypassed _)=S.empty
resultPlacedNames (Placed _ _ r _ projection)=M.keysSet (M.differenceWith (\a b->if a==b then Nothing else Just a) projection (Turns.rewriteInput r))
resultProductParameters :: Result -> ProductParameters
resultProductParameters result=case result of
  Bypassed p->fromProgram p
  Placed p _ _ _ _->fromProgram p
  where
    fromProgram (Program native _ layouts _ interfaces _ _)=
      checkedProductParameters layouts (programTypes (closedInput (Native.nativeClosed native))) interfaces
resultNotes :: Result -> [String]
resultNotes (Bypassed _)=[]
resultNotes (Placed _ _ r _ _)=Turns.rewriteNotes r
resultGroups :: Result -> [Turns.Group]
resultGroups (Bypassed _)=[]
resultGroups (Placed _ _ r _ _)=Turns.rewriteGroups r
resultGenerated :: Result -> M.Map Name Turns.Generated
resultGenerated (Bypassed _)=M.empty
resultGenerated (Placed _ _ r _ _)=Turns.rewriteGenerated r
resultAnalysis :: Result -> Maybe Analysis
resultAnalysis (Bypassed _)=Nothing
resultAnalysis (Placed _ a _ _ _)=Just a
resultTyped :: Result -> Maybe Typed.Program
resultTyped (Bypassed _)=Nothing
resultTyped (Placed _ _ _ p _)=Just p
bypass :: Program -> Result
bypass=Bypassed

-- All linked artifacts share the costs of the same checked program.
placePrograms :: Ord key => Options -> M.Map Name Measure -> M.Map key Program -> Either String (M.Map key Result)
placePrograms opts measures programs=do
  plans<-planPrograms opts measures programs
  M.traverseWithKey (\key (Plan view arities rewrite)->finish (programs M.! key) view arities rewrite Typed.build) plans

-- Where the regions go, decided for every artifact of an image at once. The
-- plan names functions and parameters; the programs themselves are not
-- changed. A later checked stage may change them (settle).
data Plan=Plan Analysis (M.Map Name Int) Turns.Rewrite
-- caller -> the callees whose calls take a call region
planCallTargets :: Plan -> M.Map Name (S.Set Name)
planCallTargets (Plan _ _ r)=Turns.rewriteCallTargets r
-- the functions of the loops and receive loops that take a region
planMembers :: Plan -> S.Set Name
planMembers (Plan _ _ r)=Turns.rewriteMembers r
planArities :: Plan -> M.Map Name Int
planArities (Plan _ arities _)=arities

planPrograms :: Ord key => Options -> M.Map Name Measure -> M.Map key Program -> Either String (M.Map key Plan)
planPrograms opts measures programs=case M.elems programs of
  []->Right M.empty
  first:rest->do
    mapM_ (sameAuthority first) rest
    let faces=M.unions (map programInterfaces (M.elems programs))
    world<-foldM merge M.empty (map programCore (M.elems programs))
    let view=derive measures world
    traverse (\input->planWith opts faces input view) programs
  where
    merge world local=do
      forM_ (M.toList (M.intersectionWith (,) world local)) $ \(name,(a,b))->
        unless (sameFunction a b) (Left ("region context: conflicting post-linked definition "++name))
      pure (local `M.union` world)

-- The plan made for an earlier form of this artifact, placed in the program
-- a later checked stage made of it. That stage kept the planned groups'
-- functions, their parameters and their calls in result position, and the
-- call regions are in its code (Core.Typed.Pipeline.callRegionsProgram).
settle :: Plan -> Program -> Either String Result
settle (Plan view arities rewrite) input=do
  rebased<-Turns.rebase rewrite (programCore input)
  finish input view arities rebased Typed.rebuild

finish :: Program -> Analysis -> M.Map Name Int -> Turns.Rewrite
       -> (Native.NativeCore -> M.Map Name Int -> Turns.Rewrite -> Either String Typed.Program) -> Either String Result
finish input view arities rewrite make=do
  typed<-make (programNative input) arities rewrite
  projection<-Typed.emitProgram typed
  published<-Turns.publish rewrite projection
  pure (Placed input view published typed projection)

sameAuthority :: Program -> Program -> Either String ()
sameAuthority (Program _ worldNs worldLayouts worldModel _ _ _) (Program _ ns layouts model _ _ _)=
  unless (ns==worldNs && model==worldModel && constructorLayouts layouts==constructorLayouts worldLayouts
    && shapeLayouts layouts==shapeLayouts worldLayouts) (Left "region context: checking namespace/layout model mismatch")

-- Standalone/report clients may supply a different local body. Such a body
-- still derives its own view and cannot borrow stale costs or interfaces.
place :: Options -> Context -> Program -> Either String Result
place opts (Context source measures base) input=do
  sameAuthority source input
  let world=analysisProgram base
      local=programCore input
      view=if M.isSubmapOfBy (==) local world then base else derive measures (local `M.union` world)
  Plan _ arities rewrite<-planWith opts (programInterfaces source) input view
  finish input view arities rewrite Typed.build

planWith :: Options -> M.Map Name Interface -> Program -> Analysis -> Either String Plan
planWith opts worldFaces (Program native _ _ model faces p joins) view=do
  let allCode=analysisProgram view
      signatures=faces `M.union` worldFaces
      arities=M.map (length . fst) allCode
      checked=M.map Native.checkedFunction (Native.nativeDefinitions native)
  sites<-Sites.callSites model arities checked
  rewrite<-Turns.receiveTurns (rawFloats opts) (loopRegions opts) (callRegions opts) (receiveLoops opts) (persistentLoop opts) (analysisCosts view) signatures model sites
    allCode joins p
  pure (Plan view (M.map interfaceArity signatures) rewrite)
