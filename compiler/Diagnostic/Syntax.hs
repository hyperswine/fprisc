{-# LANGUAGE DeriveGeneric #-}
-- Semantic source diagnostics. Text never encodes ownership of a source
-- location or definition. Legacy marker formatting exists only for old APIs.
module Diagnostic.Syntax
  (Diagnostic(..), DiagnosticFact(..), Severity(..), DiagnosticCode(..), RemarkKind(..), DefinitionStyle(..), diagnostic, inDefinition, aboutDefinition,
   renderLegacyDiagnostic, diagnosticBody, unhashed, Called(..), asWritten) where
import Data.Char (isAlpha, isAlphaNum, isHexDigit)
import qualified Data.Map.Strict as M
import GHC.Generics (Generic)
import Control.DeepSeq (NFData)
import Source.Span
data Severity = Error | Warning | Note deriving (Eq,Ord,Show,Generic)
data RemarkKind = FusionRemark | RegionRemark | InlineRemark | CallbackRemark | TypeSpecRemark deriving (Eq,Ord,Show,Generic)
data DiagnosticCode = InferenceError | TypeMismatch | UnboundName | CoverageError
  | ParseError | MissingPeriod | MissingElse | MissingThen | MissingClosingParen
  | MissingClosingBracket | MissingClosingBrace | MissingClosingQuote | MissingSemicolon
  | MissingCaseBar | WrongArrow | UnknownEscape | BadName
  | SignatureGenerality | SafetyError | MeasureError | LinearityError | EffectError
  -- a definition under a name a later version gives a meaning (today: toString); a warning, never an error
  | ReservedName
  | OptimizationRemark RemarkKind deriving (Eq,Ord,Show,Generic)
data DefinitionStyle = ContextPrefix | MentionedInMessage deriving (Eq,Ord,Show,Generic)
-- Only argument checks know which side of a conflict was expected.
data DiagnosticFact = UnknownName String (Maybe String)
  | ArgumentMismatch String String String
  | ConflictingTypes String String String
  -- A definition whose type is not what its signature says: the name, the
  -- signature's type and the definition's.
  | DeclaredMismatch String String String
  -- A call whose callee is known not to be a function: the context and its type.
  | NotAFunction String String
  -- A call with more arguments than its head takes: the context, how many it
  -- takes and how many the whole call gives.
  | ArgumentCount String Int Int
  deriving (Eq,Show,Generic)
instance NFData DiagnosticFact
data Diagnostic = Diagnostic
  { diagnosticSeverity :: Severity, diagnosticCode :: DiagnosticCode,
    diagnosticOwner :: Maybe String, diagnosticOffset :: Maybe SourceOffset,
    diagnosticSpan :: Maybe SourceSpan, diagnosticMessage :: String,
    diagnosticFact :: Maybe DiagnosticFact, diagnosticDefinitionStyle :: DefinitionStyle }
  deriving (Eq,Show,Generic)
diagnostic :: DiagnosticCode -> Maybe SourceOffset -> String -> Diagnostic
diagnostic code offset message=Diagnostic
  { diagnosticSeverity=Error, diagnosticCode=code, diagnosticOwner=Nothing,
    diagnosticOffset=offset, diagnosticSpan=Nothing, diagnosticMessage=message,
    diagnosticFact=Nothing, diagnosticDefinitionStyle=ContextPrefix }
inDefinition :: String -> Diagnostic -> Diagnostic
inDefinition owner d=case diagnosticOwner d of Nothing->d {diagnosticOwner=Just owner}; _->d
aboutDefinition :: String -> Diagnostic -> Diagnostic
aboutDefinition owner d=d {diagnosticOwner=Just owner,diagnosticDefinitionStyle=MentionedInMessage}
-- A text without the module hashes in it. Inside the compiler a module's function is
-- `share@0b80...`: that tells a reader nothing, and is no name a program can write.
-- Diagnostics keep them, for a name says where it is defined; whoever prints one, or
-- puts one into a program, takes them out (Compiler.Editor).
unhashed :: String -> String
unhashed text=case text of
  '@':rest | (h,after) <- span isHexDigit rest, length h==32 -> unhashed after
  c:rest -> c:unhashed rest
  [] -> []
-- What sources call a module, by its hash: the name that the source with one hash
-- ("" is the program itself) gives the module with another, and the path it is used by.
data Called = Called { calledIn :: M.Map (String,String) String, usedAs :: M.Map String String }
-- A diagnostic that names things as the module it is about writes them: `G.Sub` for
-- the `Sub` of `G = use "std/game"`. Two modules may both have a `Sub`, and "the
-- types Sub and Sub do not match" would help nobody. A name from a module that this
-- one does not import has the path behind it: `Sub (std/game)`.
asWritten :: Called -> Diagnostic -> Diagnostic
asWritten called d=d {diagnosticMessage=named (diagnosticMessage d),diagnosticFact=fact <$> diagnosticFact d}
  where
    here=maybe "" (drop 1 . dropWhile (/='@')) (diagnosticOwner d)
    fact f=case f of
      UnknownName n guess->UnknownName n (named <$> guess)
      ArgumentMismatch ctx a b->ArgumentMismatch (named ctx) (named a) (named b)
      ConflictingTypes ctx a b->ConflictingTypes (named ctx) (named a) (named b)
      DeclaredMismatch n a b->DeclaredMismatch (named n) (named a) (named b)
      NotAFunction ctx a->NotAFunction (named ctx) (named a)
      ArgumentCount ctx takes given->ArgumentCount (named ctx) takes given
    named text=case text of
      c:_ | isAlpha c || c `elem` "_$", (name,rest) <- span inName text -> case rest of
        '@':more | (h,after) <- span isHexDigit more, length h==32 -> said name h++named after
        _ -> name++named rest
      c:rest -> c:named rest
      [] -> []
    inName c=isAlphaNum c || c `elem` "_$.'#"
    said name h
      | h==here=name
      | Just alias <- M.lookup (here,h) (calledIn called)=alias++"."++name
      | otherwise=name++maybe "" (\path -> " ("++path++")") (M.lookup h (usedAs called))
diagnosticBody :: Diagnostic -> String
diagnosticBody d=definitionPrefix d++diagnosticMessage d
renderLegacyDiagnostic :: Diagnostic -> String
renderLegacyDiagnostic d=definitionPrefix d
  ++ maybe "" (\(SourceOffset o) -> "@"++show o++"~ ") (diagnosticOffset d)
  ++ diagnosticMessage d
definitionPrefix :: Diagnostic -> String
definitionPrefix d=case diagnosticDefinitionStyle d of
  ContextPrefix->maybe "" (\n -> "in "++n++": ") (diagnosticOwner d)
  MentionedInMessage->""

instance NFData Severity
instance NFData RemarkKind
instance NFData DiagnosticCode
instance NFData Diagnostic
instance NFData DefinitionStyle
