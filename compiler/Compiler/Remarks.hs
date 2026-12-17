-- Adapt retained pass facts to the public remark vocabulary. No decisions
-- are rediscovered by parsing rendered notes or generated assembly.
-- See `Diagnostic.Render` for the full compiler diagnostics map.
module Compiler.Remarks (collect,writeRemarks,traceFunction) where
import qualified Core.Typed.Syntax as D
import Core.Typed.Pipeline (closedDecisions)
import qualified Diagnostic.Remark as R
import qualified Diagnostic.Render as D
import qualified Compiler.Native.Core as N
import qualified Compiler.Native.Regions as Regions
import qualified Core.Typed.Fusion as F
import qualified Core.Typed.FusionSafety as S
import qualified ReceiveTurns as Turns
import Core.Syntax (Core(..), definitionReferences)
import Core.Typed.ProductReturns (productWorkerWidth)
import Precond (PreNote(..), renderNote)
import Data.List (intercalate, stripPrefix)
import System.Exit (die)
import Data.Graph (SCC(..),stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as Set
import System.IO (hPutStrLn,stderr)

collect :: [N.NativeCore] -> [Regions.Result] -> [F.FusionNote] -> [R.Remark]
collect natives regions fusion=Set.toAscList (Set.fromList (fusions++boundaries++attempts++typeSpecialization))
  where
    program=M.unions (map N.nativeProgram natives)
    homes=M.unions [M.map N.checkedOwner (N.nativeDefinitions native) | native<-natives]
    sourceOwner n=M.findWithDefault n n homes
    recursive=Set.fromList [sourceOwner n | CyclicSCC ns<-stronglyConnComp
      [(n,n,Set.toList (definitionReferences body `Set.intersection` M.keysSet program)) | (n,body)<-M.toList program],n<-ns]
    groups=concatMap Regions.resultGroups regions
    receiving=Set.fromList [sourceOwner n | g<-groups,not (Turns.groupPure g),n<-Turns.groupMembers g]
    heat n | n `Set.member` receiving=R.ReceiveLoop
           | n `Set.member` recursive=R.RecursiveGroup
           | otherwise=R.Cold
    attempts=[case decision of
      D.InlineDecision n target why->R.Remark n (heat n) (R.InlineAttempt target why)
      D.CallbackDecision n target why->R.Remark n (heat n) (R.CallbackAttempt target why)
      | native<-natives,decision<-closedDecisions (N.nativeClosed native)]
    typeSpecialization=[R.Remark n (heat n) (R.TypeSpecializationFallback why)
      | native<-natives,(n,why)<-N.nativeTypeSpecNotes native]
      ++[R.Remark owner (heat owner) (R.TypeSpecializationInstance name)
        | native<-natives,(name,owner)<-M.toList (N.nativeTypeInstances native)]
    fusions=map fusionRemark fusion
    fusionRemark (F.FusionNote n _ _ _ why)=R.Remark n (heat n) (refusal why)
    fusionRemark (F.ListNote n _ _ _ why)=R.Remark n (heat n) (refusal why)
    refusal why=case why of
      F.CallbackEffect name cause->R.CallbackEffect name (effect cause) (S.renderReason cause)
      F.CaptureEffect->R.CaptureEffect;F.CaptureBudget->R.CaptureBudget
    effect why=case why of
      S.UnknownFunction _->R.UnknownFunction;S.Primitive _->R.Primitive;S.Partial _->R.Partial
      S.UnknownCall _->R.UnknownCall;S.FunctionValue _->R.FunctionValue;S.Recursive _->R.Recursive
      S.Failure->R.Failure;S.Unsupported _->R.Unsupported
    boundaries=[R.Remark (sourceOwner n) (heat (sourceOwner n)) (if Turns.groupPure g then R.LoopRegionPlaced
      else if Turns.groupLooped g then R.ReceiveRegionPlaced else R.ReceiveTrampolinePlaced)
      | g<-groups,n<-Turns.groupMembers g]

writeRemarks :: R.Mode -> D.Sources -> D.Anchors -> [R.Remark] -> IO ()
writeRemarks R.Off _ _ _=pure ()
writeRemarks mode sources anchors remarks=do
  if mode==R.JSON then hPutStrLn stderr (R.renderInputs sources) else pure ()
  mapM_ (hPutStrLn stderr . render) (filter (R.selected mode) remarks)
  where render=if mode==R.JSON then R.renderJSON sources anchors else R.renderText sources anchors

-- Match against source definitions even when no out-of-line body survives.
traceFunction :: String -> D.Sources -> D.Anchors -> ([(String,String)], [PreNote])
              -> Int -> Bool -> [N.NativeCore] -> [R.Remark] -> IO ()
traceFunction query sources anchors (aliases,guards) width callbacks cores remarks =
  case filter matches (M.keys anchors) of
    [] -> die ("error: --trace-fn unknown definition " ++ query)
    [name] -> report name
    names -> die ("error: --trace-fn ambiguous " ++ query ++ ": " ++ intercalate ", " (map display names))
  where
    say = hPutStrLn stderr
    labels n = [a ++ "." ++ base | let (base,suffix) = break (=='@') n,
                 (a,h) <- aliases, suffix == '@':h]
    display n = case labels n of a:_ -> a; [] -> n
    matches n = query == n || query == takeWhile (/='@') n || query `elem` labels n
    program = M.unions (map N.nativeProgram cores)
    homes = M.unions (map (M.map N.checkedOwner . N.nativeDefinitions) cores)
    origin n = M.findWithDefault n n homes
    report name = do
      let (file,line) = anchors M.! name
          owns n = n == name || origin n == name || n == "$precond0." ++ name
          relevant r = owns (R.owner r) || case R.reason r of
            R.InlineAttempt n _ -> owns n
            R.CallbackAttempt n _ -> owns n
            _ -> False
      say ("trace " ++ display name ++ " " ++ file ++ ":" ++ show line)
      mapM_ (say . renderNote) [g | g <- guards, owns (pnCaller g) || pnCallee g == name]
      if callbacks then pure () else say "callback specialization disabled by policy"
      mapM_ (say . R.renderText sources anchors) (filter relevant remarks)
      if width < 2 then say "product returns disabled by target or policy" else do
        let sites = [(caller,w,k) | (caller,body) <- M.toList program,
                      w <- Set.toAscList (definitionReferences body),
                      Just k <- [productWorkerWidth w],
                      Just callee <- [stripPrefix ("$worker.ret" ++ show k ++ ".") w],
                      owns caller || owns callee]
        mapM_ (\(caller,w,k) -> say ("product return applied: " ++ caller ++ " consumes " ++
          show k ++ " register fields via " ++ w)) sites
        mapM_ (\n -> say ("product materialized in checked Core: " ++ n ++
          " returns constructed fields through ordinary result convention"))
          [n | (n,(_,body)) <- M.toList program, owns n, productWorkerWidth n == Nothing, builds body]
    builds (CLet _ _ e) = builds e
    builds (CIf _ a b) = builds a || builds b
    builds (CMk _ _ (_:_:_)) = True
    builds _ = False
