{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Intent: Where a program's definitions are in its text (`bindAnchors`, `evalAnchors`),
-- so that a message about one can name its line, and the parser's own errors
-- (`parseDiagnostics`). A name has an anchor if it starts a line; a message about any
-- other keeps its words and goes without a line.
--
-- Source definition anchors and compatibility API for diagnostic rendering.
-- See `Diagnostic.Render` for the full compiler diagnostics map (structured
-- diagnostics, `Compiler.Remarks`, and `Sol.Diagnostic`).
module Frontend.Diagnostics
  ( Anchors,
    Sources,
    bindAnchors,
    evalAnchors,
    anchorMsg,
    parseDiagnostics,
    renderParseFailure,
  )
where

import qualified Diagnostic.Render as Render
import qualified Diagnostic.Syntax as D
import Source.Span (pointSpan, SourceOffset(..))
import Frontend.Lexer (expressionPeriod)
import Frontend.Parser (program)
import Data.Char (isDigit, isLetter)
import qualified Data.List.NonEmpty as NE
import qualified Data.Set as Set
import Data.Void (Void)
import Text.Megaparsec (parse, ParseErrorBundle(..), ParseError(..), ErrorItem(..),
                        ErrorFancy(ErrorFail), errorBundlePretty, errorOffset, parseErrorTextPretty)
import Core.Syntax ( Name )
import Data.List ( dropWhileEnd, isInfixOf, isPrefixOf, nub, sort )
import Frontend.Syntax ( STop(TSig, TBind, TShape, TStruct) )
import qualified Data.Map.Strict as M
    ( fromList, Map )

type Anchors = M.Map Name (FilePath, Int)

bindAnchors :: FilePath -> String -> [STop] -> Anchors
bindAnchors file src tops =
  M.fromList [(n, (file, ln)) | n <- names, Just ln <- [findLn (baseName n)]]
  where
    names = nub ([n | TBind n _ _ _ <- tops] ++ [n | TSig n _ _ <- tops] ++ [n | TShape n _ <- tops] ++ [n | TStruct n _ _ <- tops])
    baseName = takeWhile (/= '@')
    srcLines = zip [1 :: Int ..] (lines src)
    findLn tok =
      case [i | (i, l) <- srcLines, tok `isPrefixOf` l, defLike (drop (length tok) l)] of
        (i : _) -> Just i
        [] -> Nothing -- struct fields etc. define off-column: no anchor, graceful
    defLike (c : _) = c `elem` (" \t:=(" :: String)
    defLike [] = True

type Sources = M.Map FilePath String

-- rewrite one diagnostic (spans steps 1-3, best available precision):
--
--   "in NAME: @OFF~ msg"  -> "file:line:col: in NAME: msg"   (step 3:
--       Infer stamped the enclosing statement mark's source offset)
--   "in NAME: ...'tok'..." -> "file:line:col: in NAME: ..."  (step 2:
--       the first word-boundary occurrence of the token the message
--       names, scanned within NAME's definition range)
--   "in NAME: msg"         -> "file:line: in NAME: msg"      (step 1:
--       NAME's definition line)
--
-- messages without a known "in NAME:" prefix pass through untouched.
-- The stamp is machinery, never output: EVERY path below drops it, so a
-- message that cannot be positioned (a bind with no col-0 definition --
-- prelude, struct-expanded, generated) still reads as prose instead of
-- leaking "@6~ ".
-- `> expr.` statements are top-level too, and the sol profile reports
-- their errors as `in <eval N>:`. They start at column 0 like every other
-- top declaration, so the same col-0 scan anchors them by ordinal.
evalAnchors :: FilePath -> String -> Anchors
evalAnchors file src =
  M.fromList
    [ ("<eval " ++ show i ++ ">", (file, ln))
      | (i, ln) <- zip [1 :: Int ..] [ln | (ln, l) <- zip [1 ..] (lines src), take 1 l == ">"]
    ]

anchorMsg :: Sources -> Anchors -> String -> String
anchorMsg = Render.anchorLegacyMessage

-- Use parser expectations, never the wording of a pretty-printed error.
-- Keep the original bundle for everything outside this small pilot, including
-- any independent errors registered before the parser stopped.
parseDiagnostics :: FilePath -> String -> ParseErrorBundle String Void -> ([D.Diagnostic], String)
parseDiagnostics path src bundle = (map fst (NE.toList items), errorBundlePretty (bundle {bundleErrors = fmap snd items}))
  where
    items = fmap describe (bundleErrors bundle)
    -- The parser may consume the next declaration as another argument.
    -- Ask the grammar for the insertion point (before trivia), then check
    -- the entire repair. Never discard additional registered errors.
    describe (TrivialError off _ expected)
      | NE.length (bundleErrors bundle) == 1,
        Set.member (Tokens (NE.fromList ".")) expected,
        take 1 (drop off src) `elem` ["=",":"],
        let start = off - length (takeWhile (/='\n') (reverse (take off src))),
        start > 0, c:_ <- drop start src, isLetter c || c == '_',
        Left prefix <- parse program path (take start src),
        [TrivialError pos (Just EndOfInput) wants] <- NE.toList (bundleErrors prefix),
        Set.member expressionPeriod wants,
        Right _ <- parse program path (take pos src ++ "." ++ drop pos src) =
          friendly pos D.MissingPeriod "I expected a period after this definition. Add `.` here before the next definition."
    -- Some Megaparsec versions stop at the next definition's equals sign
    -- after reading its name and parameters as part of a signature. Confirm
    -- that the previous declaration is a signature and that the full repair parses.
    describe (TrivialError off _ expected)
      | NE.length (bundleErrors bundle) == 1,
        Set.member (Tokens (NE.fromList ".")) expected,
        '=':_ <- drop off src,
        let start = off - length (takeWhile (/='\n') (reverse (take off src))),
        start > 0,
        Just pos <- declarationEnd (start - 1),
        Right prefix <- parse program path (take pos src ++ "."),
        TSig{}:_ <- reverse prefix,
        Right _ <- parse program path (take pos src ++ "." ++ drop pos src) =
          missingDeclarationPeriod pos
    -- A step of a body with no `;` runs on into the next line, so the parser
    -- stops a line or more after the mistake, at the `.` that ends the body
    -- or at the `=` of the next step. Look back through the definition for
    -- the nearest line end where a `;` makes the whole file parse, and point
    -- there. The reader study of 25 December 2026 found the bare
    -- "unexpected '.'" one line late sends a reader to the wrong line.
    describe (TrivialError off (Just (Tokens found)) expected)
      | NE.length (bundleErrors bundle) == 1,
        Set.member (Tokens (NE.fromList ";")) expected,
        NE.head found `elem` ".=",
        pos:_ <- [p | p <- stepEnds off, Right _ <- [parse program path (take p src ++ ";" ++ drop p src)]] =
          friendly pos D.MissingSemicolon "I expected a semicolon here. Every step of a body but the last ends with `;`. Add `;` at the end of this line."
    -- Two case arms with no `|` between them. The parser reads the second
    -- arm's pattern as more of the first arm's body and stops at its `->`, or
    -- stops at the pattern when it cannot be an argument (`_`). Try a `|`
    -- before each word of the line up to there: when exactly one place makes
    -- the file parse, that is the place. With several (`f Some y ->` splits
    -- two ways) the message says the rule and points where the parser stopped.
    describe (TrivialError off _ expected)
      | NE.length (bundleErrors bundle) == 1,
        Set.member (Tokens (NE.fromList "|")) expected,
        "->" `isInfixOf` takeWhile (/= '\n') (drop off src),
        fits@(_:_) <- [p | p <- wordStarts off ++ [off], Right _ <- [parse program path (take p src ++ "| " ++ drop p src)]] =
          let rule = "I expected `|` before this case arm. Every arm after the first starts with `|`."
          in case fits of
               [p] -> friendly p D.MissingCaseBar (rule ++ " Add `|` here.")
               _ -> friendly off D.MissingCaseBar rule
    -- A declaration with no period, found by a rule that reports in its own
    -- words (a signature run on into the next line fails as "expected
    -- uppercase identifier" at its `:`). The words are not inspected: the
    -- period is tried at the end of the declaration, and suggested only when
    -- the whole file then parses.
    describe (FancyError off _)
      | NE.length (bundleErrors bundle) == 1,
        Just pos <- declarationEnd off,
        Right _ <- parse program path (take pos src ++ "." ++ drop pos src) =
          missingDeclarationPeriod pos
    describe err =
      let off = errorOffset err
          at code msg = (D.diagnostic code Nothing msg)
            {D.diagnosticSpan = Just (pointSpan path (SourceOffset off))}
      in case explain err of
        Just (code,msg) -> friendly off code msg
        Nothing -> (at D.ParseError (parseErrorTextPretty err), err)
    -- The ends of the lines before the one that holds `off`, back to the
    -- start of its definition (the nearest line that begins in column 0),
    -- nearest first: the offset after each line's last character that is not
    -- a space. Blank lines have none.
    stepEnds off =
      let before = lines (take off src)
          earlier = if null before then [] else init before
          starts = scanl (\o l -> o + length l + 1) 0 earlier
          body = takeWhile' (reverse (zip starts earlier))
          takeWhile' [] = []
          takeWhile' (x@(_, l):rest') = x : if atLeft l then [] else takeWhile' rest'
          atLeft l = case l of c:_ -> c /= ' ' && c /= '\t'; [] -> False
          trimmed l = length (dropWhileEnd (`elem` " \t\r") l)
      in [o + trimmed l | (o, l) <- body, trimmed l > 0]
    -- where each word of the line that holds `off` starts, before `off`
    wordStarts off =
      let start = off - length (takeWhile (/= '\n') (reverse (take off src)))
          line = take (off - start) (drop start src)
      in [start + i | (i, c) <- zip [0 ..] line, c /= ' ', i == 0 || line !! (i - 1) == ' ']
    -- The end of the declaration that holds `off`: after the last character
    -- that is not a space, on the last line before the next one that begins
    -- in column 0. Nothing when no declaration follows it.
    declarationEnd off =
      let rows = zip (scanl (\o l -> o + length l + 1) 0 (lines src)) (lines src)
          atLeft l = case l of c:_ -> c /= ' ' && c /= '\t' && c /= '\r'; [] -> False
          (before, after') = span (\(o, _) -> o <= off) rows
          own = reverse (takeUntil (atLeft . snd) (reverse before))
          more = takeWhile (not . atLeft . snd) after'
          takeUntil _ [] = []
          takeUntil stop (x:xs) = x : if stop x then [] else takeUntil stop xs
          trimmed l = length (dropWhileEnd (`elem` " \t\r") l)
      in case (reverse [o + trimmed l | (o, l) <- own ++ more, trimmed l > 0], drop (length more) after') of
           (pos:_, _:_) -> Just pos
           _ -> Nothing
    missingDeclarationPeriod pos =
      friendly pos D.MissingPeriod "I expected a period here. Add `.` to end this declaration before the next one starts."
    friendly pos code msg =
      ((D.diagnostic code Nothing msg) {D.diagnosticSpan = Just (pointSpan path (SourceOffset pos))},
       FancyError pos (Set.singleton (ErrorFail msg)))
    explain (TrivialError off found expected)
      -- `__x`: the parser stops at a word no rule begins with
      | take 2 rest == "__", c:_ <- dropWhile (== '_') rest, isLetter c || isDigit c =
          let word = takeWhile (\ch -> isLetter ch || isDigit ch || ch `elem` "_'") rest
          in Just (D.BadName, "A name starts with a letter, or with one `_` and then a letter or a digit. `" ++ word ++ "` starts with two `_`.")
      | take 2 rest == "=>" && wants "->" =
          Just (D.WrongArrow, "I expected `->` here, not `=>`. Write `->`.")
      -- after a backslash in a string: the list is what the parser accepts here
      | off > 0, src !! (off - 1) == '\\', wants "n", wants "\\", c:_ <- rest =
          let known = sort [k | Tokens (k NE.:| []) <- Set.toList expected]
              shown k = "`\\" ++ (if k == 'x' then "xHH" else [k]) ++ "`"
          in Just (D.UnknownEscape, "I don't know the escape `\\" ++ [c] ++ "` in this string. After a `\\` a string takes one of " ++ unwords (map shown known) ++ ".")
      | wants "]", take 1 rest == ";", Right _ <- parse program path (take off src ++ "]" ++ rest) =
          Just (D.MissingClosingBracket, "I expected a closing bracket here. Add `]` to close the list.")
      | eofHere && Set.member expressionPeriod expected =
          let whereTo = case reverse (take off src) of
                '"':_ -> "after the closing quote"
                _ -> "at the end of the expression"
          in Just (D.MissingPeriod, "I expected a period to end this top-level expression. Add a period (.) " ++ whereTo ++ ".")
      | eofHere && wants "\"" && wants "\\" && wants "{" =
          Just (D.MissingClosingQuote, "I expected a closing double quote. Add `\"` to end the string.")
      | wants "]" && (eofHere || take 1 rest `elem` [".",")","}"]) =
          Just (D.MissingClosingBracket, "I expected a closing bracket here. Add `]` to close the list.")
      | wants "}" && (eofHere || take 1 rest `elem` [".",")","]"]) =
          Just (D.MissingClosingBrace, "I expected a closing brace here. Add `}` to close the group.")
      | wants "then" && (atEnd || take 4 rest == "else") =
          Just (D.MissingThen, "I expected `then` after the condition. Write `if condition then value else alternative`.")
      | wants "else" && atEnd =
          Just (D.MissingElse, "I expected an `else` branch. Add `else` followed by the value to use when the condition is false.")
      | wants ")" && (eofHere || take 1 rest `elem` [".","]","}"]) =
          Just (D.MissingClosingParen, "I expected a closing parenthesis here. Add `)` to close the group.")
      where
        wants token = Set.member (Tokens (NE.fromList token)) expected
        eofHere = found == Just EndOfInput
        rest = drop off src
        atEnd = eofHere || take 1 rest `elem` [".",")","]","}",",",";"]
    explain _ = Nothing

renderParseFailure :: FilePath -> String -> ParseErrorBundle String Void -> String
renderParseFailure path src = snd . parseDiagnostics path src
