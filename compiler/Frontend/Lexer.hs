{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Token parsers and lexical identifier rules.
module Frontend.Lexer
  ( Gate (..),
    P,
    effectsOn,
    setEffects,
    usedEffects,
    sc,
    lexeme,
    symbol,
    identChar,
    reserved,
    nameSegment,
    wildcard,
    dottedIdent,
    lowerName,
    pName,
    lowerNameRaw,
    lowerSegment,
    upperName,
    integer,
    integerN,
    parens,
    braces,
    brackets,
    dotTerm,
    expressionTerm,
    expressionPeriod,
    pipeSep,
    eqSign,
    keyword,
  )
where

import Control.Monad ( when, void )
import Control.Monad.State.Strict ( State, gets, lift, modify' )
import Core.Syntax ( Name, isTypeName, isValueName )
import Data.Char ( isAlphaNum, isDigit, isLetter )
import Data.List ( intercalate )
import Data.List.NonEmpty ( NonEmpty(..) )
import qualified Data.Set as Set
import Data.Void ( Void )
import Text.Megaparsec
    ( (<|>),
      empty,
      option,
      optional,
      oneOf,
      satisfy,
      between,
      many,
      some,
      getInput, getOffset, parseError, ParseError(TrivialError), ErrorItem(..),
      ParsecT,
      MonadParsec(notFollowedBy, takeWhileP, lookAhead, try) )
import Text.Megaparsec.Char ( char, hexDigitChar, space1, string )
import qualified Text.Megaparsec.Char.Lexer as L
    ( decimal, skipLineComment, lexeme, space, symbol )

-- The parser tracks whether this file has the `effects`
-- feature (`profile base, effects.`, docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md).
-- The profile line sets it; the named-effect productions read it, so with the
-- feature off their words are ordinary identifiers.
-- `gateUsed`: the file wrote effect syntax (so a project default it parsed
-- under is part of what it means).
data Gate = Gate { gateEffects :: Bool, gateUsed :: Bool, trailingSpace :: Maybe Int }

type P = ParsecT Void String (State Gate)

effectsOn :: P Bool
effectsOn = lift (gets gateEffects)

setEffects :: Bool -> P ()
setEffects on = lift (modify' (\g -> g { gateEffects = on }))

usedEffects :: P ()
usedEffects = lift (modify' (\g -> g { gateUsed = True }))

sc :: P ()
sc = do
  start <- getOffset
  L.space space1 (L.skipLineComment "#") empty
  -- Remember the insertion point before trailing whitespace and comments.
  -- Only the lexer knows whether a '#' is inside a string.
  done <- null <$> getInput
  when done $ do
    end <- getOffset
    when (start < end) $ lift (modify' (\g -> g { trailingSpace = Just start }))

lexeme :: P a -> P a
lexeme = L.lexeme sc

symbol :: String -> P String
symbol = L.symbol sc

identChar :: Char -> Bool
identChar c = isAlphaNum c || c == '_' || c == '\''

reserved :: [String]
reserved = ["fn", "case", "of", "if", "then", "else", "Type", "Sig", "Struct", "use"]

-- One part of a dotted name: a letter, then letters, digits, `_` and `'`. One `_`
-- may stand in front, which marks the name as not for use outside its module
-- (docs/2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md N4).
nameSegment :: P String
nameSegment = segmentFrom isLetter

-- the same for a value's name in ASCII, with no word reserved
lowerSegment :: P String
lowerSegment = segmentFrom (\c -> c >= 'a' && c <= 'z')

segmentFrom :: (Char -> Bool) -> P String
segmentFrom start = do
  mark <- option "" (try ("_" <$ char '_' <* lookAhead (satisfy (\c -> start c || isDigit c))))
  c <- satisfy (\c -> start c || not (null mark))
  rest <- takeWhileP Nothing identChar
  pure (mark ++ c : rest)

-- `_` alone: the pattern that binds nothing
wildcard :: P ()
wildcard = lexeme . try $ void (char '_' <* notFollowedBy (satisfy identChar))

dottedIdent :: P [String]
dottedIdent = lexeme $ do
  first <- nameSegment
  rest <- many (try (char '.' *> nameSegment))
  let n = first : rest
  when (first `elem` reserved) $ fail ("reserved word: " ++ first)
  pure n

lowerName :: P Name
lowerName = try $ do
  segs <- dottedIdent
  case segs of
    [s] | isValueName s -> pure s
    _ -> fail "expected simple lowercase identifier"

pName :: P Name
pName = try (parens operatorName) <|> lowerName
  where
    operatorName = lexeme (some (oneOf "+-*/%^=!<>|$?"))

-- a lower identifier WITHOUT the reserved-word check: for positions
-- that are syntactically unambiguous (signature names, use aliases),
-- where `use : String -> Module.` must be admissible as a name.
lowerNameRaw :: P Name
lowerNameRaw = try (lexeme lowerSegment)

upperName :: P Name
upperName = try $ do
  segs <- dottedIdent
  case segs of
    s : _ | isTypeName s -> pure (intercalate "." segs)
    _ -> fail "expected uppercase identifier"

integer :: P Integer
integer = integerN False

-- An Int literal has any size (docs/2026-12-02-V1-INT-AND-ADDITIONS-AMENDMENT.md
-- A7): one past the small range is built exactly where it is lowered.
integerN :: Bool -> P Integer
integerN _ = lexeme $ do
  n <- L.decimal
  hex <- optional (lookAhead (try (oneOf ("xX" :: String) *> hexDigitChar)))
  when (n == 0 && hex /= Nothing) $
    fail "0x...: FP-RISC has no hexadecimal literal; write the number in decimal"
  -- `1_000` would otherwise be the number 1 beside the name `_000`
  grouped <- optional (lookAhead (try (char '_' *> satisfy isDigit)))
  when (grouped /= Nothing) $
    fail "a number is written without `_` between its digits"
  pure n

-- 1.5 / 2.0e-3 : an F64 literal.  `try` in term backtracks cleanly on
-- "1." (int + the clause terminator) since the fraction needs a digit.
-- A tagged V carries 62 payload bits, not 64, so the literal desugars
-- as f64frombits hi lo (two tagged 32-bit halves spliced by the prim);
-- no new AST node, no Core change, and float literals in patterns are
-- impossible by construction (deliberately: compare with <=, not ==).
-- ONE numeric literal parser, so the width is decided in ONE place:
--
--   1        Int                 1.5      F64 (a fraction implies F64)
--   1.5f     F32                 2f       F32  (suffix wins; no '.' needed)
--   1.5d     F64 (explicit)      2d       F64
--   1e3      F64                 1.5e-3f  F32
--
-- The suffix must not be followed by more identifier characters, so
-- `2fold` stays `2` applied to `fold` and only a deliberate `2f` is a
-- literal.  `1.` still lexes as Int 1 + the clause terminator: the
-- fraction is inside `try` and needs a digit after the dot.
--
-- F64 splices as f64frombits hi lo; F32 takes f32frombits. On RV32
-- code generation pools immutable boxes for these raw literal words,
-- because a tagged Int cannot carry every binary32 bit pattern.
parens :: P a -> P a
parens = between (symbol "(") (symbol ")")

braces :: P a -> P a
braces = between (symbol "{") (symbol "}")

brackets :: P a -> P a
brackets = between (symbol "[") (symbol "]")

dotTerm :: P ()
dotTerm = lexeme . try $ void (char '.' <* notFollowedBy nameSegment)

-- A dot elsewhere can be a projection or part of a signature. Only mark
-- a complete binding or evaluation followed by EOF.
expressionPeriod :: ErrorItem Char
expressionPeriod = Label ('p' :| "eriod after a top-level expression")

expressionTerm :: P ()
expressionTerm = do
  done <- null <$> getInput
  if not done then dotTerm else do
    end <- getOffset
    start <- lift (gets trailingSpace)
    parseError (TrivialError (maybe end id start) (Just EndOfInput) (Set.singleton expressionPeriod))

pipeSep :: P ()
pipeSep = lexeme . try $ void (char '|' <* notFollowedBy (oneOf ">?"))

eqSign :: P ()
eqSign = lexeme . try $ void (char '=' <* notFollowedBy (char '='))


keyword :: String -> P ()
keyword w = lexeme . try $ void (string w <* notFollowedBy (satisfy identChar))
