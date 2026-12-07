-- Typed expressions through layout planning and closure lifting. Identities, not display spellings,
-- resolve local references. Erasure is an explicit boundary for passes that
-- have not migrated yet; it is not a typed optimization result.
module Core.Typed.Syntax
  ( Binder(..), Reference(..), Origin(..), Expr(..), Node(..), Function(..), TypeContext(..), Pattern(..), PatNode(..), Alternative(..), Guard(..), MatchStyle(..), patternBinders, assumedArm,
    CodeId(..), CodeKind(..), CodeFunction(..), CodeContract(..), codeContract, codeAsFunction,
    UpdatePlan(..), UpdateBranch(..), UpdateField(..),
    binderType, functionType, lambdaView, unNote, applicationSpineOnto, applicationSpine, annotatedApplicationSpine,
  Decision(..), InlineReason(..), CallbackReason(..)
) where
import Source.Span (SourceOffset)
import Core.Identity
import Core.Syntax (isAssumption)
import Type.Syntax (Type(..), Scheme(..))
import Ownership.Shape (LShape)
import qualified Data.Map.Strict as M
import Compiler.VectorLayout (VectorBuilder)
import qualified Core.VectorRead as Read

data Binder = Binder
  { binderId :: !BinderId, binderName :: String,
    binderScheme :: Scheme, binderShape :: LShape } deriving (Show)
data Reference = Local !BinderId | Global String Scheme deriving (Show)
data Origin = Checked !ExprId | Reinstantiated !ExprId | Generated deriving (Eq, Show)
data Expr = Expr
  { exprType :: Type, exprShape :: LShape, exprOrigin :: Origin,
    exprOffset :: Maybe SourceOffset, exprNode :: Node } deriving (Show)
data Node
  = Var Reference
  | IntValue Integer
  | LinkerAddress String
  | StringValue String
  | Apply Expr Expr
  | Lambda [Binder] Expr
  | Let Binder Expr Expr
  | LetRec Binder Expr Expr
  | If Expr Expr Expr
  | BoolValue Bool
  | BoolTest Bool Expr
  | Note Expr
  | Construct String [Expr]
  | TupleValue [Expr]
  | ListValue [Expr]
  | RecordValue [(String,Expr)]
  | RecordField Expr [String]
  | RecordUpdate Expr [([String],Expr)]
  | PlannedUpdate Expr UpdatePlan
  | ResultPipe Expr Expr
  | Sequence Expr Expr
  | LetPattern Pattern Expr Expr
  | Match MatchStyle [Expr] [Alternative]
  | ClosureValue CodeId [BinderId]
  | CodeCall CodeId [BinderId] [Expr]
  | JoinCall CodeId [BinderId] [Expr]
  | MatchTail MatchStyle [Expr] [Alternative] Expr
  | Fail String
  | LayoutLiteral String
  | VectorBuild VectorBuilder Expr
  -- A logical pair whose physical allocation is elided. Admitted only as
  -- the immediate RHS of a two-field tuple-pattern binding.
  | VectorReadPair Read.Read [Expr] Expr
  | CallRegion Expr
  | EntryTick
  -- Internal builder protocol. The marker names the private root/cursor
  -- parameters; TrmcProof checks freshness, all callers and every use.
  -- LShape describes owned payloads, not unique list-cell provenance.
  | ListBuilder BinderId BinderId Expr
  | SetField Expr Int Expr
  -- A product written in place (a constructor, tuple or record value, or an
  -- update of the local itself), built over the cell the local holds. The
  -- cell is the local's alone and the local is not read afterwards
  -- (Core.Typed.Reuse proves both).
  | ReuseCell BinderId Expr
  -- The value of a let or a pattern binding, or the first part of a
  -- sequence: a tree of lets and tests that ends in one tuple or record
  -- shape on every path (or in an update planned over one record layout),
  -- whose local is read only by field, or not at all. Its fields answer in
  -- registers, the branches meeting in one join, and no cell is built
  -- (Core.Typed.LocalProducts.localPacksClosed).
  | LocalPack Expr
  deriving (Show)
-- Layout copies retain opaque row fields without inventing language types for
-- them. Only replacements contain expressions, each with its checked type.
data UpdatePlan = UpdatePlan [String] [UpdateBranch] deriving (Show)
data UpdateBranch = UpdateBranch Int [(String,UpdateField)] deriving (Show)
data UpdateField = KeepField | ReplaceField Expr | NestedUpdate UpdatePlan deriving (Show)
data Pattern = Pattern
  { patType :: Type, patDisplay :: String, patNode :: PatNode } deriving (Show)
data PatNode = Bind Binder | Wildcard | IntegerPattern Integer | StringPattern String
  | ConstructorPattern String [Pattern] | TuplePattern [Pattern]
  | RecordPattern [(String,Binder)] deriving (Show)
data Guard = BoolGuard Expr | PatternGuard Pattern Expr deriving (Show)
data Alternative = Alternative [Pattern] [Guard] Expr deriving (Show)
data MatchStyle = CaseMatch | FunctionMatch String deriving (Eq,Show)
data TypeContext = TypeContext [String] (M.Map String Scheme) deriving (Show)
-- The passing arm of an assumption (Precond.assumeAtoms): a test whose other
-- arm is the dead arm with the assumption text. It emits no code, so a pass
-- that measures a body reads the passing arm alone.
assumedArm :: Expr -> Maybe Expr
assumedArm e = case exprNode e of
  Match CaseMatch [_] [Alternative [_] [] body, Alternative [_] [] bad] | failing bad -> Just body
  MatchTail CaseMatch [_] [Alternative [_] [] body, Alternative [_] [] bad] _ | failing bad -> Just body
  -- a closed case binds its scrutinee first
  Let b _ inner | Just body <- assumedArm inner, scrutinee (binderId b) inner -> Just body
  If _ body bad | failing bad -> Just body
  _ -> Nothing
  where
    scrutinee u x = case exprNode x of
      Match _ [s] _ | Var (Local v) <- exprNode s -> v == u
      MatchTail _ [s] _ _ | Var (Local v) <- exprNode s -> v == u
      _ -> False
    failing x = case exprNode x of
      Note y -> failing y
      Fail m -> isAssumption m
      _ -> False
patternBinders :: Pattern -> [Binder]
patternBinders p = case patNode p of
  Bind b -> [b]
  ConstructorPattern _ ps -> concatMap patternBinders ps
  TuplePattern ps -> concatMap patternBinders ps
  RecordPattern fs -> map snd fs
  _ -> []
data Function = Function
  { functionName :: String, functionParameters :: [Binder],
    functionBody :: Expr } deriving (Show)
-- Capture schemes are separate from the ordinary argument/result arrow.
-- Capturing a let-polymorphic value must not pretend it is a monomorphic arg.
newtype CodeId = CodeId String deriving (Eq,Ord,Show)
-- EntryCode is invoked explicitly and never denotes a first-class function
-- value. Removing all callback parameters can leave a nullary computation.
data CodeKind = ClosureCode | JoinCode | EntryCode deriving (Eq,Show)
data CodeFunction = CodeFunction
  { codeId :: CodeId, codeKind :: CodeKind, codeCaptures :: [Binder],
    codeParameters :: [Binder], codeBody :: Expr } deriving (Show)
data CodeContract = CodeContract
  { contractKind :: CodeKind, contractQuantifiers :: ([Int],[Int]), contractCaptures :: [(Scheme,LShape)],
    contractParameters :: [Type], contractResult :: Type } deriving (Show)
codeContract :: CodeFunction -> CodeContract
codeContract f=CodeContract (codeKind f) ([],[]) [(binderScheme b,binderShape b) | b<-codeCaptures f]
  (map binderType (codeParameters f)) (exprType (codeBody f))
codeAsFunction :: CodeFunction -> Function
codeAsFunction f=let CodeId name=codeId f in Function name (codeCaptures f++codeParameters f) (codeBody f)
binderType :: Binder -> Type
binderType b = case binderScheme b of Forall _ _ t -> t
functionType :: Function -> Type
functionType f = foldr (TFn . binderType) (exprType (functionBody f)) (functionParameters f)
-- Source notes carry locations, not initialization effects. Recursive locals
-- must initialize a function; arbitrary strict recursive values have no knot.
lambdaView :: Expr -> Maybe ([Binder],Expr)
lambdaView e=case exprNode e of
  Note x->lambdaView x
  Lambda ps body | not (null ps)->Just (ps,body)
  _->Nothing

-- Advisory pass decisions (formerly Core.Typed.Syntax)
data InlineReason=Inlined | RecursiveCallee | NullaryCallee
  | OverWeight Int Int -- observed weight (or lower bound), limit
  | UsesForbiddenGlobal [String] | ArityMismatch Int Int Int Int
  | ContractInstantiation deriving (Eq,Ord,Show)
data CallbackReason=Specialized | OverArity Int Int | TooDeep Int Int
  | TooManyClones Int Int | OverNodeBudget Int Int | Unification
  | EscapingType | RetainedArityOverflow | NoKnownArgument | Unstable | UnsafeArgument | UnknownTarget
  deriving (Eq,Ord,Show)
data Decision=InlineDecision String String InlineReason
  | CallbackDecision String String CallbackReason deriving (Eq,Ord,Show)

-- Operand inspection may look through checked notes. Passes which need the
-- annotated head itself stop at the first note instead.
unNote :: Expr -> Expr
unNote e = case exprNode e of
  Note x -> unNote x
  _ -> e

applicationSpine, annotatedApplicationSpine :: Expr -> (Expr,[Expr])
applicationSpine e = applicationSpineOnto e []
annotatedApplicationSpine e = collectApplications id e []

-- The accumulator form is also exported by Core.Typed.Callback.Model.
applicationSpineOnto :: Expr -> [Expr] -> (Expr,[Expr])
applicationSpineOnto = collectApplications unNote

collectApplications :: (Expr -> Expr) -> Expr -> [Expr] -> (Expr,[Expr])
collectApplications view e args = case exprNode headExpr of
  Apply f arg -> collectApplications view f (arg:args)
  _ -> (headExpr,args)
  where headExpr = view e
