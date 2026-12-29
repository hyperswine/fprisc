-- Source declaration admission and diagnostics for explicit C exports.
-- The ordinary unit checker has already accepted these declarations. This
-- owner projects their boundary types once and produces checked adapter plans.
module Compiler.Native.Exports
  (PreparedExport, ExportError(..), prepareExports, prepareUniformExports, prepareUniformExportsWith, exportDescription, exportAdapter, wordProgram, prepareWordExports) where
import Control.Monad (unless)
import Data.List (nub)
import Data.Maybe (isNothing)
import Core.Syntax (Core(..), Prog)
import Codegen.Target.Common (functionSymbol)
import Frontend.Syntax (STop(..),Ty(..))
import Codegen.Export.Plan
import Representation.Types (CallSignature,Rep(..),signatureParts)
import qualified Data.Map.Strict as M

data ExportError = ExportError {exportSource :: String, exportMessage :: String} deriving (Eq,Show)
data PreparedExport = PreparedExport String CheckedAdapter deriving (Eq,Show)
exportAdapter :: PreparedExport -> CheckedAdapter
exportAdapter (PreparedExport _ adapter)=adapter
exportDescription :: PreparedExport -> String
exportDescription (PreparedExport name checked)=
  let plan=adapterPlan checked;CExportSymbol public=adapterPublic plan;sig=adapterSignature plan
  in "export "++public++" : "++unwords (map show (signatureParams sig))++" -> "++show (signatureResult sig)++"  ("++name++")"

prepareExports :: FloatABI -> [(String,String)] -> [STop] -> M.Map String Int -> (String -> String) -> Either ExportError [PreparedExport]
prepareExports=prepareWith ckindOf planAdapter M.empty

prepareWordExports :: String -> FloatABI -> [(String,String)] -> [STop] -> M.Map String Int -> (String -> String) -> Either ExportError [PreparedExport]
prepareWordExports word=prepareWith kind planAdapter M.empty
  where kind (TCon n []) | n == word = Right KWord
        kind _ = Left ("raw word v1 requires " ++ word)
prepareUniformExports :: FloatABI -> [(String,String)] -> [STop] -> M.Map String Int -> (String -> String) -> Either ExportError [PreparedExport]
prepareUniformExports=prepareUniformExportsWith M.empty
-- Checked aggregates and explicit uniform variables cross as owned tagged C
-- values. Hidden fields and open rows still need complete layout authority.
prepareUniformExportsWith :: M.Map String CallSignature -> FloatABI -> [(String,String)] -> [STop] -> M.Map String Int -> (String -> String) -> Either ExportError [PreparedExport]
prepareUniformExportsWith=prepareWith ckindOf planUniformAdapter
prepareWith :: (Ty -> Either String CKind) -> (FloatABI -> CExportSymbol -> FprEntrySymbol -> Signature -> Either String CheckedAdapter) -> M.Map String CallSignature -> FloatABI -> [(String, String)] -> [STop] -> M.Map String Int -> (String -> String) -> Either ExportError [PreparedExport]
prepareWith classify planner checked abi requests declarations arities target=traverse one requests
  where
    baseName=takeWhile (/='@')
    signatures=M.fromListWith (++) [(baseName q,[(q,as,r)]) | TSig q (as,r) _<-declarations]
    one (name,public)=do
      let bad=Left . ExportError name
          admit=either bad Right
      (q,as,r)<-case M.lookup name signatures of
        Just [entry]->Right entry
        Just _->bad "ambiguous: more than one signature by that name"
        Nothing->bad "no declared signature (an export is a contract: write `name : A -> B .`)"
      actual<-maybe (bad "no such function in this unit") Right (M.lookup q arities)
      admit (checkExportArity abi (length as) actual)
      let (params,resultRep)=maybe ([],Nothing) signatureParts (M.lookup q checked)
          kind ty known=case classify ty of
            Right scalar->Right scalar
            Left why->case known of
              Just UniformRep->Right KValue
              Just TextRep->Right KValue
              Just LayoutRep {}->Right KValue
              _->Left why
      kinds<-admit (sequence (zipWith kind as (params++repeat Nothing)))
      result<-admit (kind r resultRep)
      checked<-admit (planner abi (CExportSymbol public) (FprEntrySymbol (target q)) (Signature kinds result))
      pure (PreparedExport q checked)

ckindOf :: Ty -> Either String CKind
ckindOf ty=case ty of
  TCon "Int" []->Right KInt
  TCon "I64" []->Right KWord
  TCon "Addr" []->Right KAddr
  TCon "Bool" []->Right KBool
  TCon "Unit" []->Right KUnit
  TCon "F64" []->Right KF64
  TCon "F32" []->Right KF32
  _->Left ("not a C-representable type: "++show ty++" (Int, I64, Addr, Bool, Unit, F64, F32 cross the boundary)")

-- Intent: admit only complete, first-order XLEN circuits. Every reachable
-- value is a word by construction, including intermediate lets. In particular
-- a normal managed I32 must never be confused with an unboxed RV32 argument.
wordProgram :: String -> [STop] -> [STop] -> [(String,String)] -> Prog
            -> Either String (Prog, [(String,Int)])
wordProgram word declarations imports exports prog = do
  let isWord (TCon n []) = n == word
      isWord _ = False
      signature (TSig n (as,r) guards)
        | not (null as) && length as <= 8 && all isWord (r:as)
          && all isNothing guards = Right (n,length as)
        | otherwise = Left ("raw word v1: " ++ n ++ " requires 1..8 " ++ word ++ " arguments and one " ++ word ++ " result without refinements")
      signature _ = Left "raw word v1: expected a signature"
      matches n = [t | t@(TSig m _ _) <- declarations, m == n]
      checkLocal (n,(xs,_)) = case matches n of
        [t] -> do
          (key,k) <- signature t
          unless (k == length xs) (Left ("raw word v1: arity mismatch for " ++ n))
          pure (key,k)
        _ -> Left ("raw word v1: missing or ambiguous signature for " ++ n)
  external <- traverse signature imports
  local <- traverse checkLocal (M.toList prog)
  let arities = M.fromList (local ++ external)
      symbols = map snd exports ++ map (functionSymbol . fst) external
  unless (M.size arities == length local + length external && length symbols == length (nub symbols))
    (Left "raw word v1: duplicate linker symbol or declaration")
  let operators = [(word ++ "." ++ op, "$arc." ++ word ++ suffix)
                  | (op,suffix) <- [("+","add"),("-","sub"),("and","and"),("or","or"),("xor","xor")]]
      lower env (CVar n) | n `elem` env = Right (CVar n)
      lower env (CLet n rhs body) = CLet n <$> lower env rhs <*> lower (n:env) body
      lower env expr@(CApp _ _) = do
        let collect (CApp f x) xs = collect f (x:xs)
            collect f xs = (f,xs)
        case collect expr [] of
          (CVar n,args) -> do
            target <- case lookup n operators of
              Just primitive | length args == 2 -> Right primitive
              _ | M.lookup n arities == Just (length args) -> Right n
              _ -> Left ("raw word v1: unsupported operation or call " ++ n)
            foldl CApp (CVar target) <$> traverse (lower env) args
          _ -> Left "raw word v1: indirect call"
      lower _ _ = Left "raw word v1: expected a word parameter, let, direct call or supported word operation"
      body (xs,e) = do e' <- lower xs e; pure (xs,e')
  lowered <- traverse body prog
  pure (lowered,external)
