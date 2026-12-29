-- Versioned editor output from the ordinary checking pipeline. This owns no
-- inference rules. Types are published only after every checking gate passes.
module Compiler.Editor
  (Report, disabled, run, context, source, resolvedImport, builtins, diagnostics, say, refuse, refusal, titled, legacy, problem, types, inferredTypes, resources) where
import Control.Exception (try, catch, IOException, displayException, evaluate)
import Control.Monad (forM)
import Infer.Pretty (renderType)
import Type.Syntax (Scheme(..))
import qualified Resource.Analysis as Resource
import qualified Resource.SmallInt as SmallInt
import qualified Cost as C
import Core.Syntax (Prog, Name)
import qualified Precond
import System.Timeout (timeout)
import System.Environment (lookupEnv)
import Text.Read (readMaybe)
import Data.IORef
import qualified Data.Map.Strict as M
import Diagnostic.JSON (object, array, string)
import Data.Char (ord)
import Data.Bits (xor)
import Data.Word (Word64)
import Numeric (showHex)
import qualified Data.ByteString as BS
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Diagnostic.Render as D
import Diagnostic.Syntax
import Source.Span
import System.Directory (makeAbsolute)
import System.Exit (ExitCode(..),exitWith)
import System.IO (hPutStrLn,stderr,stdout)

data State = State D.Sources D.Anchors [(String,Diagnostic)] [(String,String)] String [(String,String)] [String] String
type Report = Maybe (IORef State)
disabled :: Report
disabled = Nothing

-- What the checker says to a person goes to stderr (v1.0 semantics §7), so a
-- refused compile leaves stdout empty: that stream carries only a finished
-- compile's log and the reports a flag asked for. In editor mode stderr is
-- reserved for the versioned JSON report, and the human text goes to stdout.
--
-- The text is written in one piece. stderr is unbuffered, so hPutStr would
-- write it a character at a time and two compilers under `make -j` would
-- interleave inside a word. A name is said as its module writes it.
say :: Report -> String -> IO ()
say report = BS.hPut (maybe stderr (const stdout) report) . TE.encodeUtf8 . T.pack . unhashed

refuse :: Report -> String -> IO a
refuse report msg = say report msg >> exitWith (ExitFailure 1)

-- one phase's refusal: its title, then a line for each problem
refusal :: Report -> String -> [String] -> IO a
refusal report title msgs = refuse report (unlines (titled title msgs))

titled :: String -> [String] -> [String]
titled title msgs = ("=== " ++ title ++ " ===") : map ("  * " ++) msgs

run :: Bool -> FilePath -> (Report -> IO ()) -> IO ()
run False _ action = action Nothing
run True root action = do
  ref <- newIORef (State M.empty M.empty [] [] "not-requested" [] [] "{}")
  let ioFailure :: IOException -> IO ()
      ioFailure e = do
        problem (Just ref) "io" (displayException e) Nothing
        hPutStrLn stderr (displayException e)
        exitWith (ExitFailure 1)
  result <- try (action (Just ref) `catch` ioFailure) :: IO (Either ExitCode ())
  let ok = case result of Left (ExitFailure _) -> False; _ -> True
  State sources anchors ds ts resourceStatus rs edges signatures <- readIORef ref
  absRoot <- makeAbsolute root
  pairs <- forM (M.keys sources) $ \f -> do a <- makeAbsolute f; pure (f,a)
  let paths=M.fromList pairs
      file f=M.findWithDefault absRoot f paths
      pos l c=object [("line",show (max 0 (l-1))),("character",show (max 0 (c-1)))]
      location d=case D.diagnosticLocation (D.resolveDiagnostic sources anchors d) of
        Just (AtPoint f l c) -> [("file",string (file f)),("start",pos l c),("precision",string "point")]
        Just (AtLine f l) -> [("file",string (file f)),("start",pos l 1),("precision",string "definition")]
        Nothing -> [("file",string absRoot),("start",pos 1 1),("precision",string "file")]
      diagnosticJSON (code,d)=object ([("code",string code),("kind",string (show (diagnosticCode d))),
        ("severity",show (case diagnosticSeverity d of Error->1::Int; Warning->2; Note->3)),
        ("message",string (unhashed (diagnosticBody d)))] ++ location d ++ details (diagnosticFact d))
      details (Just (UnknownName n guess)) = ("name",text n) : [("suggestion",text x) | Just x <- [guess]]
      details (Just (ArgumentMismatch ctx a b)) = [("context",text ctx),("expected",text a),("actual",text b)]
      details (Just (ConflictingTypes ctx a b)) = [("context",text ctx),("types",array [text a,text b])]
      details (Just (DeclaredMismatch n a b)) = [("name",text n),("expected",text a),("actual",text b)]
      details (Just (NotAFunction ctx a)) = [("context",text ctx),("actual",text a)]
      details (Just (ArgumentCount ctx takes given)) = [("context",text ctx),("takes",text (show takes)),("given",text (show given))]
      details Nothing = []
      text = string . unhashed
      -- A failed check with no error among its diagnostics (none at all, or
      -- only warnings such as a reserved name) still says that it failed:
      -- the editor then reads the compiler's own words, and a warning cannot
      -- stand in front of a refusal that has no structured form yet.
      silent=not ok && not (any (\(_,d) -> diagnosticSeverity d==Error) ds)
      errors=if silent then ds++[("check-failed",diagnostic InferenceError Nothing "Compiler check failed; see compiler output for details.")] else ds
      typeJSON (n,t)=case M.lookup n anchors of
        Just (f,l) | M.member f sources -> Just (object [("file",string (file f)),("name",string (takeWhile (/='@') n)),("type",string t),("start",pos l 1)])
        _ -> Nothing
      resourceJSON (n,value)=case M.lookup n anchors of
        Just (f,l) | M.member f sources -> Just (object
          [("file",string (file f)),("name",string (takeWhile (/='@') n)),
           ("declaration",string n),("start",pos l 1),("precision",string "definition"),("summary",value)])
        _ -> Nothing
      payload=object [("editorVersion","2"),("positionEncoding",string "utf-32"),("ok",if ok then "true" else "false"),
        ("root",string absRoot),("algorithm",string "fnv1a-64-utf8"),
        ("imports",array (reverse edges)),("builtins",signatures),
        ("inputs",array [object [("file",string (file f)),("digest",string (digest body))] | (f,body)<-M.toAscList sources]),
        ("diagnostics",array (map diagnosticJSON errors)),
        -- inferred types are reported even when a later check fails: a type
        -- error elsewhere must not hide every other definition's type on hover
        -- (inferredTypes drops the definitions that own a type error)
        ("types",array [v | nt<-ts, Just v<-[typeJSON nt]]),
        ("resourceVersion","2"),("resourceModel",string "native-source-v1"),
        ("resourceStatus",string (if ok then resourceStatus else "check-failed")),
        ("resources",array [v | ok, r<-rs, Just v<-[resourceJSON r]])]
  hPutStrLn stderr payload
  case result of Left code -> exitWith code; Right () -> pure ()

-- An empty importer means the root script (Sol expands from its directory).
resolvedImport :: Report -> FilePath -> String -> Maybe (FilePath, String, FilePath) -> IO ()
resolvedImport Nothing _ _ _ = pure ()
resolvedImport (Just ref) importer spec selected = do
  parent <- if null importer then pure "" else makeAbsolute importer
  fields <- case selected of
    Nothing -> pure [("file","null")]
    Just (file, hash, candidate) -> do
      target <- makeAbsolute file
      tried <- makeAbsolute candidate
      pure [("file",string target),("hash",string hash),("candidate",string tried)]
  let edge = object ([("from",string parent),("spec",string spec)] ++ fields)
  modifyIORef' ref $ \(State s a d t status rs es bs) -> State s a d t status rs (edge:es) bs

builtins :: Report -> M.Map Name Scheme -> IO ()
builtins Nothing _ = pure ()
builtins (Just ref) env = do
  let signatures = object [(n,string (renderType ty)) | (n,Forall _ _ ty) <- M.toList env]
  modifyIORef' ref $ \(State s a d t status rs es _) -> State s a d t status rs es signatures

context :: Report -> D.Sources -> D.Anchors -> IO ()
context Nothing _ _ = pure ()
context (Just ref) ss aa=modifyIORef' ref $ \(State s a d t status rs es bs)->State (M.union ss s) (M.union aa a) d t status rs es bs
source :: Report -> FilePath -> String -> IO ()
source r f s=context r (M.singleton f s) M.empty
diagnostics :: Report -> String -> [Diagnostic] -> IO ()
diagnostics Nothing _ _=pure ()
diagnostics (Just ref) code ds=modifyIORef' ref $ \(State s a d t status rs es bs)->State s a (d++map (\item -> (code,item)) ds) t status rs es bs
legacy :: Report -> String -> [String] -> IO ()
legacy r code=diagnostics r code . map D.legacyDiagnostic
problem :: Report -> String -> String -> Maybe SourceSpan -> IO ()
problem r code message at=diagnostics r code [(diagnostic InferenceError Nothing message) {diagnosticSpan=at}]
types :: Report -> [(String,String)] -> IO ()
types Nothing _=pure ()
types (Just ref) ts=modifyIORef' ref $ \(State s a d _ status rs es bs)->State s a d ts status rs es bs

-- The types inference produced, minus the definitions a type error names:
-- their notes would be a guess. Sent as soon as inference ends, so a later
-- failure (a type error elsewhere, safety, linearity) keeps them.
inferredTypes :: Report -> [Diagnostic] -> [(String,String)] -> IO ()
inferredTypes r errs ts = types r [nt | nt@(n,_) <- ts, not (bad n)]
  where owners=[o | Just o <- map diagnosticOwner errs]
        bare=takeWhile (/='@')
        bad n=any (\o -> o == n || bare o == bare n) owners

digest :: String -> String
digest s=let h=BS.foldl' (\v b->(v `xor` fromIntegral b)*1099511628211) (14695981039346656037::Word64) (TE.encodeUtf8 (T.pack s))
             hex=showHex h "" in replicate (16-length hex) '0'++hex

-- Fully force optional summaries inside the budget. Required contract checks
-- have already completed; timeout discards only resource presentation.
resources :: Report -> Prog -> Precond.PreTable -> Resource.Analysis -> IO ()
resources Nothing _ _ _ = pure ()
resources (Just ref) prog predicates analysis = do
  configured <- lookupEnv "FPR_EDITOR_RESOURCE_BUDGET_MS"
  let surface = Resource.parameters analysis
      budget = maybe 1000 (max 0 . min 10000) (configured >>= readMaybe)
      rows = [(n, summary n derived effective) | (n,(derived,effective)) <- M.toAscList (Resource.equations analysis)]
      relied = Resource.assumptions analysis (M.keysSet (Resource.equations analysis))
      force = sum [sum (map ord (n ++ json)) | (n,json) <- rows]
      summary n derived effective =
        let rename = Resource.sourced analysis n
            assumed unit = SmallInt.named ((if unit == "abstract-operations" then SmallInt.workAssumes else SmallInt.allocAssumes)
              (M.findWithDefault mempty n relied))
            -- "conditional": it holds while the Ints of these operations stay small
            bound unit cost = let c = rename cost; smalls = assumed unit in object
              [("unit",string unit),
               ("status",string (if not (null (C.omegas c) && null (C.coefsIn c)) then "unknown" else if null smalls then "proved" else "conditional")),
               ("display",string (C.prettyCost c)),("expression",costJSON c),
               ("unknowns",array (map string (C.omegas c ++ map ("coefficient " ++) (C.coefsIn c)))),
               ("assumes",array (map string smalls))]
            equation e = object [("work",bound "abstract-operations" (C.ceWork e)),
                              ("allocation",bound "requested-cell-bytes" (C.ceAlloc e))]
            declared = case M.lookup n (Resource.declarations analysis) of
              Nothing -> object []
              Just d -> object ([("work",bound "abstract-operations" c) | Just c <- [C.dWork d]] ++
                             [("allocation",bound "requested-cell-bytes" c) | Just c <- [C.dAlloc d]])
         in object [("scope",string "native-source"),("provenance",string "checked-source-cost-equations"),
           ("parameters",array (map string (M.findWithDefault [] n surface))),
           ("domains",array [string (Precond.renderP p) | Just (_,p) <- M.findWithDefault [] n predicates]),
           ("inferred",equation derived),("effective",equation effective),("declared",declared),
           ("stack",string "not-inferred"),("liveHeap",string "not-published"),("targetTime",string "unavailable")]
  done <- timeout (budget * 1000) (evaluate force)
  let (status, values) = case done of Nothing -> ("budget-limited",[]); Just _ -> ("complete",rows)
  modifyIORef' ref $ \(State s a d t _ _ es bs) -> State s a d t status values es bs

-- JSON algebra is versioned independently of display text. Integers are
-- decimal strings so JavaScript cannot silently round large bounds.
costJSON :: C.Cost -> String
costJSON c = case c of
  C.CN n -> atom "constant" (show n)
  C.CP n -> atom "parameter" n
  C.CLen n -> atom "length" n
  C.CW n -> atom "callback-work" n
  C.CA n -> atom "callback-allocation" n
  C.CO n -> atom "unknown" n
  C.CK n -> atom "coefficient" n
  C.CV n -> atom "unknown-signed" n
  C.CAdd xs -> branch "add" xs
  C.CMul xs -> branch "multiply" xs
  C.CMax xs -> branch "max" xs
  C.CMin xs -> branch "min" xs
  C.CNat x -> branch "nonnegative" [x]
  C.CDivC x k -> object [("op",string "ceil-divide"),("argument",costJSON x),("divisor",string (show k))]
  where
    atom tag value = object [("op",string tag),("value",string value)]
    branch tag xs = object [("op",string tag),("arguments",array (map costJSON xs))]
