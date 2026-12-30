{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Surface grammar; normalization and lowering have separate owners.
module Frontend.Parser
  ( program,
    programWith,
    expr,
    immediateMarker,
    statementResult,
    utf8Bytes,
  )
where

import Control.Monad ( guard, unless, void, when )
import Control.Monad.State.Strict ( runState )
import qualified Data.List.NonEmpty as NE
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Core.Syntax ( isValueName )
import Data.Void ( Void )
import Data.Bits ( shiftR, xor, (.&.) )
import Data.Char ( isAlphaNum, isSpace )
import Data.List ( (\\), dropWhileEnd, foldl', intercalate, nub, sort, transpose )
import Frontend.Lexer
    ( P,
      Gate(..),
      effectsOn,
      setEffects,
      usedEffects,
      sc,
      lexeme,
      symbol,
      identChar,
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
      pipeSep,
      eqSign,
      keyword )
import Frontend.MemoryLayout ( expandLayout )
import Frontend.Normalize ( declaredProfile, effectiveFeatures, featureNames, profileDefaults, profileNames, solSource )
import Frontend.Syntax
    ( Ty(..),
      STop(TBind, TEval, TSigDef, TStruct, TUse, TSig, TType, TShape,
           TAlias, TRefine, TCoeffect, TEffect, TOpClass, TCoType), MutClass (..),
      SGuard(..),
      SPat(..),
      SStmt(SBindPat, SBind, SUnit),
      Seg(SegStr, SegExpr),
      SHandlerArm(..),
      SExpr(..) )
import Frontend.LinearForms ( linearName )
import Frontend.Traverse ( coveredArm, fallthrough, guardedCase, mentioned, patVars, renameFree, sFree )
import Data.Maybe ( isJust )
import GHC.Float ( castDoubleToWord64, castFloatToWord32, double2Float )
import Text.Megaparsec
    ( (<|>),
      empty,
      optional,
      (<?>),
      anySingle,
      getOffset,
      match,
      oneOf,
      registerParseError,
      parseError,
      getParserState,
      setParserState,
      runParserT',
      Parsec,
      ParseError(FancyError),
      ErrorFancy(ErrorFail),
      ParseErrorBundle(bundleErrors),
      State(stateParseErrors, statePosState),
      PosState(pstateSourcePos),
      SourcePos(sourceName),
      satisfy,
      between,
      choice,
      option,
      many,
      manyTill,
      sepBy,
      sepBy1,
      skipManyTill,
      some,
      MonadParsec(try, lookAhead, takeWhileP, observing, takeWhile1P,
                  eof, notFollowedBy) )
import Text.Megaparsec.Char
    ( char, digitChar, hexDigitChar, string )
import qualified Data.Bits ( Bits((.&.)) )

floatLit :: P SExpr
floatLit = try $ do
  ipart <- some digitChar
  frac <- optional (try (char '.' *> some digitChar))
  ex <- optional (try ((:) <$> oneOf ("eE" :: String) <*> ((++) <$> (maybe "" pure <$> optional (oneOf ("+-" :: String))) <*> some digitChar)))
  suf <- optional (oneOf ("fFdD" :: String) <* notFollowedBy (satisfy (\c -> isAlphaNum c || c == '_')))
  sc
  let isF32 = suf `elem` [Just 'f', Just 'F']
      txt = ipart ++ maybe "" ('.' :) frac ++ maybe "" id ex
  -- an unsuffixed whole number with no fraction/exponent is an Int:
  -- this parser runs BEFORE `integer`, so it must decline those
  -- `empty`, not `fail "integer"`: a message here would be merged into
  -- the error of a literal `integer` refuses at the same position
  when (frac == Nothing && ex == Nothing && suf == Nothing) empty
  let d = read (if frac == Nothing then ipart ++ ".0" ++ maybe "" id ex else txt) :: Double
  pure $
    if isF32
      then SApp (SVar "f32frombits") (SInt (fromIntegral (castFloatToWord32 (double2Float d))))
      else
        let bits = castDoubleToWord64 d
         in SApp (SApp (SVar "f64frombits") (SInt (fromIntegral (bits `shiftR` 32))))
              (SInt (fromIntegral (bits Data.Bits..&. 0xFFFFFFFF)))

expr :: P SExpr
expr = lamE <|> opExpr
  where
    lamE = do
      keyword "fn" -- word-boundary: `fnv1a ...` is an application, not a lambda
      ps <- some lamParamPat
      _ <- symbol "->"
      buildLam ps bindBlock -- open right edge: binding stmts only; wrap in (...) for bare Unit stmts

-- a lambda parameter: a name, `_`, or an irrefutable pattern `(a, b)`, `{x, y}`.
-- Simple names and `_` keep the exact existing AST; compound irrefutable
-- patterns bind a fresh parameter and unpack in the lambda body.
lamParam :: P String
lamParam = lowerName <|> do
  o <- getOffset
  wildcard
  pure ("_$" ++ show o)

lamParamPat :: P (String, [SStmt])
lamParamPat =
  choice
    [ (, []) <$> lowerName,
      do
        o <- getOffset
        wildcard
        pure ("_$" ++ show o, []),
      do
        o <- getOffset
        fs <- braces (lowerName `sepBy1` symbol ",")
        let v = "$lp" ++ show o
        pure (v, [SBindPat (PRec fs) (SVar v)]),
      do
        o <- getOffset
        p <- parens $ do
          p0 <- patOrP
          ps' <- many (symbol "," *> patOrP)
          pure $ if null ps' then p0 else PTupP (p0 : ps')
        let v = "$lp" ++ show o
        stmts <- either fail pure (irrefutableLamStmts v p)
        pure (v, stmts)
    ]

-- The body wears its position: the linearity checker finds the type that
-- inference gave the lambda by it (Frontend.Traverse.functionKey).
buildLam :: [(String, [SStmt])] -> P SExpr -> P SExpr
buildLam ps parseBody = do
  o <- getOffset
  body <- parseBody
  let names = map fst ps
      unpacks = concatMap snd ps
  pure (SLam names (SMark o (if null unpacks then body else SBlock unpacks body)))

opExpr :: P SExpr
opExpr = dollarChain
  where
    dollarChain = do
      a <- pipeChain
      option a (symbol "$" *> (SApp a <$> dollarChain))

    pipeChain = chainl1' pipeOperand pipeOp
    pipeOperand =
      ( do
          keyword "fn"
          ps <- some lamParamPat
          _ <- symbol "->"
          buildLam ps expr
      )
        <|> orLayer
    pipeOp =
      choice
        [ SBin "|>?" <$ try (symbol "|>?"),
          SBin "|>" <$ try (symbol "|>"),
          SBin ">>" <$ try (lexeme (string ">>" <* notFollowedBy (char '=')))
        ]

    orLayer = chainl1' andLayer (SBin "or" <$ keyword "or")

    andLayer = chainl1' cmpLayer (SBin "and" <$ keyword "and")

    cmpLayer = chainl1' consLayer cmpOp
    cmpOp =
      choice
        [ SBin "==" <$ try (symbol "=="),
          SBin "!=" <$ try (symbol "!="),
          SBin "<=" <$ try (symbol "<="),
          SBin ">=" <$ try (symbol ">="),
          SBin "<" <$ try (lexeme (char '<' <* notFollowedBy (oneOf "="))),
          SBin ">" <$ try (lexeme (char '>' <* notFollowedBy (oneOf ">=")))
        ]

    consLayer = do
      a <- addLayer
      option a (try (symbol "::") *> (SBin "::" a <$> consLayer))

    addLayer = chainl1' mulLayer addOp
    addOp =
      choice
        [ SBin "+" <$ try (symbol "+"),
          SBin "-" <$ try (lexeme (char '-' <* notFollowedBy (char '>')))
        ]

    mulLayer = chainl1' unaryLayer mulOp
    mulOp =
      choice
        [ SBin "*" <$ symbol "*",
          SBin "/" <$ symbol "/",
          SBin "%" <$ symbol "%"
        ]

    -- Unary prefix `-` (looser than `^` and application, tighter than `*`/`/`):
    -- tight negative literals (`-1`, `-2.5`, `-4611686018427387904`) still
    -- parse via `negLit` in `term` for backward compatibility (`f -1`, minInt).
    unaryLayer =
      (try (lexeme (char '-' <* notFollowedBy (char '>' <|> digitChar))) *> (SUnary "-" <$> unaryLayer))
        <|> powLayer

    -- `^` binds tighter than * / % and is RIGHT-associative: 2 ^ 3 ^ 2 = 2 ^ 9
    --
    -- Intent: the sign of a power's base does not depend on a space. A tight
    -- `-2` is a literal, so `-2^2` was `(-2)^2 = 4` while `- 2^2` was
    -- `-(2^2) = -4`. A bare negative literal standing as the base of `^` is
    -- now read as the spaced form: the minus applies to the power. `(-2)^2`
    -- is still 4, and a negative literal anywhere else is unchanged.
    powLayer = do
      tight <- option False (True <$ lookAhead (try (char '-' *> digitChar)))
      a <- bangLayer
      case (tight, positiveLiteral a) of
        (True, Just base) -> option a (symbol "^" *> (SUnary "-" . SBin "^" base <$> unaryLayer))
        _ -> option a (symbol "^" *> (SBin "^" a <$> unaryLayer))
    -- the literal `negLit` negated, with its sign taken off again
    positiveLiteral e = case e of
      SInt n | n < 0 -> Just (SInt (negate n))
      SApp (SApp v@(SVar "f64frombits") (SInt hi)) lo | hi .&. 0x80000000 /= 0 -> Just (SApp (SApp v (SInt (hi `xor` 0x80000000))) lo)
      SApp v@(SVar "f32frombits") (SInt b) | b .&. 0x80000000 /= 0 -> Just (SApp v (SInt (b `xor` 0x80000000)))
      _ -> Nothing

    bangLayer = chainl1' btLayer bangOp
    bangOp = SBin "!" <$ try (lexeme (char '!' <* notFollowedBy (char '=')))

    btLayer = chainl1' appLayer btOp
    btOp =
      (\f a b -> SApp (SApp (SVar f) a) b)
        <$> try (lexeme (char '`' *> ident' <* char '`'))
      where
        ident' = nameSegment >>= \n -> n <$ guard (isValueName n)

    appLayer = delayApp <|> forceApp <|> plainApp
      where
        stopApp = keyword "and" <|> keyword "or" <|> keyword "in"
        delayApp = try $ do
          keyword "delay"
          notFollowedBy (char '.')
          notFollowedBy stopApp
          SDelay <$> appLayer
        forceApp = try $ do
          keyword "force"
          notFollowedBy (char '.')
          notFollowedBy stopApp
          a <- term
          as <- many (notFollowedBy stopApp *> term)
          pure (foldl' SApp (SForce a) as)
        plainApp = do
          f <- term
          as <- many (notFollowedBy stopApp *> term)
          pure (foldl' SApp f as)

chainl1' :: P a -> P (a -> a -> a) -> P a
chainl1' p op = p >>= rest
  where
    rest a = (do f <- op; b <- p; rest (f a b)) <|> pure a

-- TIGHT MINUS is a literal: '-' immediately followed by a digit (no
-- space) negates the numeral -- `-1`, `-2.5`, `-1e3f`.  A SPACED
-- minus is untouched: `a - 1` is subtraction (the binary layer wins
-- wherever a left operand exists), and only `f -1`-style application
-- arguments change meaning -- the corpus had zero code uses of that
-- spelling.  Floats negate by flipping the IEEE sign bit inside the
-- already-desugared frombits splice.
negLit :: P SExpr
negLit = try $ do
  _ <- char '-'
  e <- floatLit <|> (SInt <$> integerN True)
  pure $ case e of
    SInt n -> SInt (negate n)
    SApp (SApp v@(SVar "f64frombits") (SInt hi)) lo ->
      SApp (SApp v (SInt (hi `xor` 0x80000000))) lo
    SApp v@(SVar "f32frombits") (SInt b) -> SApp v (SInt (b `xor` 0x80000000))
    other -> other

term :: P SExpr
term =
  choice
    [ negLit,
      try floatLit,
      SInt <$> integer,
      holeLit,
      pathLit,
      stringLit,
      caseE,
      ifE,
      withE,
      getE,
      handleE,
      performE,
      forwardE,
      exitE,
      stageE,
      listLit,
      recordish,
      parensOrTuple,
      SVar <$> upperName,
      varOrProj
    ]

qualUpperName :: P String
qualUpperName =
  try
    ( do
        m <- lowerSegment
        _ <- char '.'
        u <- upperName
        pure (m ++ "." ++ u)
    )
    <|> upperName

-- Parse `Eff.op`, `Mod.Eff.op`, or `m.Eff.op` into (effName, opName).
qualEffectOp :: P (String, String)
qualEffectOp = try $ do
  raw <- qualUpperName
  case break (== '.') (reverse raw) of
    (revOp, '.' : revEff)
      | let op = reverse revOp,
        let eff = reverse revEff,
        not (null eff),
        isValueName op ->
          pure (eff, op)
    _ -> fail "expected Effect.operation"

-- The named-effect surface is behind the `effects` feature
-- (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md). With the feature off:
--
-- * `get`, `perform`, `forward` and `exit` are ordinary names, so `get Key`
--   is an application (requireEffects makes their productions not apply);
-- * a form no ordinary expression has (`with ... as ... in`, `handle ... in`,
--   `stage "L" { ... }`, the declarations and contract clauses) still parses,
--   and is reported at its own position as needing the feature (gated).
requireEffects :: P ()
requireEffects = effectsOn >>= \on -> unless on empty

gated :: String -> P a -> P a
gated = gatedUnless (const False)

-- a contract clause naming only the built-in `IO`
ioOnly :: [Maybe (String, SExpr)] -> Bool
ioOnly = all (\case Just ("$effect", SVar "IO") -> True; _ -> False)

gatedUnless :: (a -> Bool) -> String -> P a -> P a
gatedUnless free what p = do
  o <- getOffset
  x <- p
  on <- effectsOn
  unless (free x) usedEffects
  unless (on || free x) $ registerParseError (FancyError o (Set.singleton (ErrorFail
    ("`" ++ what ++ "` is effect syntax, which needs the effects feature (declare `profile base, effects.`, or `profile sol, effects.` in a Sol script)"))))
  pure x

-- `get BuildConfig` / `get Mod.BuildConfig`: retrieve a named coeffect in scope.
getE :: P SExpr
getE = try $ do
  requireEffects
  _ <- keyword "get"
  SGet <$> qualUpperName <* usedEffects

-- `with prov as BuildConfig in { body }` (immutable context) or
-- `with managed prov as MainDB in { body }` (managed provider lifecycle).
withE :: P SExpr
withE = try . gated "with" $ do
  _ <- keyword "with"
  managed <- option False (True <$ try (keyword "managed"))
  prov <- term
  _ <- keyword "as"
  c <- qualUpperName
  _ <- keyword "in"
  body <- try (braces block) <|> expr
  pure (SWith managed prov c body)

-- `perform Eff.op arg1 ... argN`: invoke an algebraic effect operation.
performE :: P SExpr
performE = try $ do
  requireEffects
  _ <- keyword "perform"
  (eff, op) <- qualEffectOp
  args <- many (notFollowedBy (keyword "and" <|> keyword "or" <|> keyword "in") *> term)
  usedEffects
  pure (SPerform False eff op args)

-- `forward Eff.op arg1 ... argN`: delegate to an outer handler from a handler arm.
forwardE :: P SExpr
forwardE = try $ do
  requireEffects
  _ <- keyword "forward"
  (eff, op) <- qualEffectOp
  args <- many (notFollowedBy (keyword "and" <|> keyword "or" <|> keyword "in") *> term)
  usedEffects
  pure (SPerform True eff op args)

-- `exit val`: exit the enclosing `handle ... in` scope from a handler arm.
exitE :: P SExpr
exitE = try $ do
  requireEffects
  _ <- keyword "exit"
  notFollowedBy (char '.')
  SExit <$> term <* usedEffects

-- `handle Eff.op p1 ... -> body | ... in { expr }`.
handleE :: P SExpr
handleE = try . gated "handle" $ do
  _ <- keyword "handle"
  arms <- handlerArm `sepBy1` pipeSep
  _ <- keyword "in"
  body <- try (braces block) <|> expr
  pure (SHandle arms body)
  where
    handlerArm = do
      (eff, op) <- qualEffectOp
      ps <- many patAtom
      _ <- symbol "->"
      o <- getOffset
      b <- bindBlock
      pure (SHandlerArm eff op ps (SMark o b))

-- `stage "Synthesis" { body }`: named workflow stage boundary.
stageE :: P SExpr
stageE = try . gated "stage" $ do
  _ <- keyword "stage"
  lbl <- term
  body <- braces block
  pure (SStage lbl body)

-- ?name / ?? — typed holes.  Parsed as the shape
--   SApp (SVar "?hole") (SStrI [SegStr name])     (name = "" for ??)
-- so every downstream pass handles them generically.  Semantics live
-- in Infer: NAMED holes typecheck the rest of the program and then
-- refuse to compile, reporting the hole's inferred type; ?? elaborates
-- to a runtime trap, so the pipeline BEFORE it still runs.
holeLit :: P SExpr
holeLit = try $ do
  _ <- char '?'
  n <- (lexeme (char '?') >> pure "") <|> lowerNameRaw
  pure (SApp (SVar "?hole") (SStrI [SegStr n]))

-- @/tmp/x.txt — sol's path literal, admitted into the shared grammar
-- as (Path "…"): structurally identical to sol's SPath desugar
-- (CApp (CVar "Path") (CStr p)), so the HostedBytecode pipeline sees
-- the value it always saw; the AOT profiles see an ordinary
-- constructor application (honest "Path is not defined" if unused
-- there).  Same trailing-dot rule as dotTerm.
pathLit :: P SExpr
pathLit = lexeme . try $ do
  _ <- char '@'
  p <- some pathElem
  pure (SApp (SVar "Path") (SStrI [SegStr p]))
  where
    pathOk c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c `elem` "./_-~"
    pathElem =
      satisfy (\c -> pathOk c && c /= '.')
        <|> try (char '.' <* lookAhead (satisfy pathOk))

varOrProj :: P SExpr
varOrProj = try $ do
  segs <- dottedIdent
  case segs of
    [s] | isValueName s -> pure (SVar s)
    s : rest | isValueName s -> pure (SProj (SVar s) rest)
    _ -> fail "not a lowercase name"

-- `(e)`, a tuple or a parenthesised block; `(e).f.g` projects a field of
-- any expression's value, as `r.f` does a name's. The `.` must follow the `)`
-- with no space and be followed by a lowercase letter, so `f (x).` still ends
-- an item.
parensOrTuple :: P SExpr
parensOrTuple = do
  e <- between (symbol "(") (char ')') parenBody
  fs <- many (try (char '.' *> nameSegment >>= \f -> f <$ guard (isValueName f)))
  sc
  pure (if null fs then e else SProj e fs)

parenBody :: P SExpr
parenBody = do
  (stmts, e) <- parensItems
  if null stmts
    then do
      es <- many (symbol "," *> expr)
      pure $ if null es then e else STup (e : es)
    else do
      grouped <- either fail pure (localClauses stmts)
      pure $ if null grouped then e else SBlock grouped e
  where
    parensItems =
      (do st <- nameStmt <|> patStmt; (rest, fin) <- blockItems; pure (st : rest, fin))
        <|> do
          o <- getOffset
          e <- expr
          semi <- optional (symbol ";")
          case semi of
            Nothing -> pure ([], e)
            Just _ -> do
              (rest, fin) <- blockItems
              pure (Right (SUnit (SMark o e)) : rest, fin)

listLit :: P SExpr
listLit = SList <$> brackets (expr `sepBy` symbol ",")

recordish :: P SExpr
recordish = braces (try litRec <|> updRec)
  where
    litRec = SRec <$> (fieldAssign `sepBy1` symbol ",")
    fieldAssign = do n <- pName; eqSign; (n,) <$> expr
    updRec = do
      m <- expr
      pipeSep
      as <- pathAssign `sepBy1` symbol ","
      pure (SUpd m as)
    pathAssign = do
      path <- dottedIdent
      eqSign
      (path,) <$> expr

-- `if c then a else b` is exactly `case c of True -> a | False -> b`: sugar,
-- no new semantics.  Both branches take the block form, as a case arm does,
-- and `else if` chains because the else branch is an expression.  (Every
-- two-way choice used to be the four-token-longer case; parsers written in
-- FP-RISC were mostly that: docs/2026-09-20-STD.md.)
ifE :: P SExpr
ifE = do
  _ <- try (keyword "if")
  c <- expr
  _ <- keyword "then"
  o1 <- getOffset
  a <- block
  _ <- keyword "else"
  o2 <- getOffset
  b <- bindBlock
  pure (SCase c [(PCon "True" [], SMark o1 a), (PCon "False" [], SMark o2 b)])

caseE :: P SExpr
caseE = do
  caseOff <- getOffset
  _ <- keyword "case"
  scrut <- expr
  _ <- keyword "of"
  rawArms <- arm `sepBy1` pipeSep
  either fail pure (desugarCase caseOff scrut rawArms)
  where
    -- arm bodies take the open-right-edge block form (bindings then a final
    -- expression) so `_ = case ... of ... -> e;` never steals the outer ';'.
    -- Wrap an arm body in `(...)` to use bare Unit statements inside it.
    arm = do
      p <- patOrP
      mGuard <- optional (try whenKw *> expr)
      _ <- symbol "->"
      o <- getOffset
      b <- bindBlock
      pure (p, mGuard, SMark o b)

-- the expression inside `{...}`.  A failure here is reported AT ITS
-- OWN POSITION: the statement around the string sits behind a `try`,
-- which would drop the error and report the next statement instead
-- (the battery saw `"{S.join}"` blamed on the line after it), so the
-- error is registered as a delayed one, the braces are skipped, and the
-- parse goes on; the bundle reports it at the end with the position.
interpolation :: P SExpr
interpolation = do
  r <- observing (expr <* char '}')
  case r of
    Right e -> pure e
    Left err -> do
      registerParseError err
      _ <- skipManyTill anySingle (char '}')
      pure (SInt 0)

stringLit :: P SExpr
stringLit = lexeme $ do
  _ <- char '"'
  segs <- manyTill seg (char '"')
  pure (SStrI (mergeSegs segs))
  where
    seg =
      choice
        [ SegExpr <$> (char '{' *> sc *> interpolation),
          SegStr . pure <$> stringEscape,
          -- A LITERAL source character is TEXT: encode it to UTF-8
          -- bytes here, at the one place that knows it came from the
          -- file rather than from a \xHH escape. FP-RISC strings are
          -- BYTE strings (strlen counts bytes, charAt returns bytes),
          -- so 'e-acute' becomes two chars and a wire escape stays one.
          -- Doing this later is impossible: by then 0xB7 could equally
          -- be a middle dot or an SPI payload byte, and guessing gets
          -- one of them wrong (it got '·' wrong, and served invalid
          -- UTF-8 to the browser).
          -- a RUN of plain characters at a time (not one per segment:
          -- that was a segment per byte, merged by repeated append)
          SegStr . utf8Bytes <$> takeWhile1P Nothing (\c -> c /= '"' && c /= '{' && c /= '\\')
        ]
    -- adjacent text segments become one, concatenated ONCE per run:
    -- merging two at a time copied the growing head at every step
    -- (quadratic: a 100 KB literal took 116 s to lex)
    mergeSegs (SegStr a : r) = let (bs, r') = textRun r in SegStr (concat (a : bs)) : mergeSegs r'
    mergeSegs (x : r) = x : mergeSegs r
    mergeSegs [] = []
    textRun (SegStr b : t) = let (bs, t') = textRun t in (b : bs, t')
    textRun t = ([], t)

-- an escape in a string literal or a string pattern: one byte
stringEscape :: P Char
stringEscape =
  char '\\'
    *> choice
      [ '\n' <$ char 'n',
        '\t' <$ char 't',
        '\r' <$ char 'r',
        '\0' <$ char '0',
        '{' <$ char '{',
        '}' <$ char '}',
        '"' <$ char '"',
        '\\' <$ char '\\',
        -- \xHH: raw byte escapes, because a HAL wants "\x01\x02" SPI
        -- payloads without a bytes-literal syntax detour
        char 'x' *> (toEnum . fromIntegral <$> hexByte)
      ]
  where
    hexByte = do
      a <- hexDigitChar
      b <- hexDigitChar
      pure (16 * hval a + hval b :: Integer)
    hval c
      | c >= '0' && c <= '9' = fromIntegral (fromEnum c - fromEnum '0')
      | c >= 'a' && c <= 'f' = fromIntegral (fromEnum c - fromEnum 'a' + 10)
      | otherwise = fromIntegral (fromEnum c - fromEnum 'A' + 10)

-- source text as the bytes a string holds
utf8Bytes :: String -> String
utf8Bytes = concatMap enc
  where
    enc c
      | v < 0x80 = [c]
      | v < 0x800 = map toEnum [0xC0 + div v 64, 0x80 + mod v 64]
      | v < 0x10000 = map toEnum [0xE0 + div v 4096, 0x80 + mod (div v 64) 64, 0x80 + mod v 64]
      | otherwise = map toEnum [0xF0 + div v 262144, 0x80 + mod (div v 4096) 64, 0x80 + mod (div v 64) 64, 0x80 + mod v 64]
      where v = fromEnum c

--------------------------------------------------------------------------------
-- Patterns
--------------------------------------------------------------------------------

-- Surface-only pattern AST supporting or-patterns (`p1 | p2`) and contextual
-- as-patterns (`pat as name`) before desugaring to `SPat` / `SCase`.
data PPat
  = PBase SPat
  | PConP String [PPat]
  | PTupP [PPat]
  | POrP PPat PPat
  | PAsP PPat String
  deriving (Show)

asKw :: P ()
asKw = void (lexeme (string "as" <* notFollowedBy (satisfy identChar)))

whenKw :: P ()
whenKw = void (lexeme (string "when" <* notFollowedBy (satisfy identChar)))

patEnd :: P ()
patEnd =
  choice
    [ void (symbol "->"),
      void pipeSep,
      void (symbol ","),
      void (symbol ")"),
      void (symbol "]"),
      void eqSign,
      void (symbol "<-"),
      whenKw
    ]

patOrP :: P PPat
patOrP = do
  leftAt <- getOffset
  (leftText, left) <- match patAsP
  option left $ do
    _ <- try pipeSep
    rightAt <- getOffset
    (rightText, right) <- match patOrP
    let leftNames = sort (pPatVars left)
        rightNames = sort (pPatVars right)
        quote text = "`" ++ dropWhileEnd isSpace text ++ "`"
        missing from to = filter (`notElem` to) from
        blame name bound absent at =
          parseError (FancyError at (Set.singleton (ErrorFail
            (quote bound ++ " binds " ++ quote name ++ ", but " ++ quote absent
             ++ " doesn't. Write a separate arm or clause for each alternative."))))
    case (missing leftNames rightNames, missing rightNames leftNames) of
      (name : _, _) -> blame name leftText rightText rightAt
      (_, name : _) -> blame name rightText leftText leftAt
      _ | leftNames /= rightNames ->
            parseError (FancyError rightAt (Set.singleton (ErrorFail
              ("Each alternative must bind each name the same number of times."))))
        | otherwise -> pure (POrP left right)

patAsP :: P PPat
patAsP = patConsP >>= go
  where
    go p =
      ( do
          n <- try (asKw *> (lowerName <|> ("_" <$ wildcard)))
          go (PAsP p n)
      )
        <|> pure p

patConsP :: P PPat
patConsP = do
  p <- patAppP
  option p (try (symbol "::") *> (PConP "Cons" . (p :) . pure <$> patConsP))

patAppP :: P PPat
patAppP =
  choice
    [ do c <- upperName; args <- many (patAtomP True); pure (PConP c args),
      patAtomP True
    ]

patAtomP :: Bool -> P PPat
patAtomP stopAtAs =
  choice
    [ PBase PWild <$ wildcard,
      PBase . PInt <$> integer,
      PBase <$> strPat,
      listPatP,
      PBase . PRec <$> braces (lowerName `sepBy1` symbol ","),
      parens patInParensP,
      PBase . flip PCon [] <$> upperName,
      do
        when stopAtAs $ do
          notFollowedBy whenKw
          notFollowedBy (try (asKw *> (void lowerName <|> wildcard) *> lookAhead patEnd))
        PBase . PVar <$> lowerName
    ]
  where
    listPatP = do
      ps <- between (symbol "[") (symbol "]") (patOrP `sepBy` symbol ",")
      pure (foldr (\p acc -> PConP "Cons" [p, acc]) (PBase (PCon "Nil" [])) ps)
    -- the bytes the literal of the same text holds, so a pattern matches the
    -- string it is written like. A pattern does not interpolate: a brace is
    -- itself there, with or without a backslash.
    strPat = lexeme $ do
      _ <- char '"'
      PStr . concat <$> manyTill (pure <$> stringEscape <|> utf8Bytes <$> takeWhile1P Nothing (`notElem` "\"\\")) (char '"')
    patInParensP = try (PBase <$> sigParam) <|> tupleOrOneP
    sigParam = do
      n <- lowerName
      _ <- lexeme (char ':' <* notFollowedBy (char ':'))
      PSig n <$> upperName
    tupleOrOneP = do
      p <- patOrP
      ps <- many (symbol "," *> patOrP)
      pure $ if null ps then p else PTupP (p : ps)

pPatVars :: PPat -> [String]
pPatVars = \case
  PBase s -> spVars s
  PConP _ ps -> concatMap pPatVars ps
  PTupP ps -> concatMap pPatVars ps
  POrP a _ -> pPatVars a
  PAsP p n -> (if n == "_" then [] else [n]) ++ pPatVars p
  where
    spVars = \case
      PVar n -> [n]
      PRec fs -> fs
      PSig n _ -> [n]
      PCon _ ps -> concatMap spVars ps
      PTup ps -> concatMap spVars ps
      _ -> []

-- patOrP checks binding agreement while it still has both source ranges.
expandOrP :: PPat -> [PPat]
expandOrP = \case
  PBase s -> [PBase s]
  PConP c ps -> map (PConP c) (mapM expandOrP ps)
  PTupP ps -> map PTupP (mapM expandOrP ps)
  PAsP p n -> map (`PAsP` n) (expandOrP p)
  POrP a b -> expandOrP a ++ expandOrP b

lowerNoAsP :: PPat -> Either String SPat
lowerNoAsP = \case
  PBase s -> Right s
  PConP c ps -> PCon c <$> mapM lowerNoAsP ps
  PTupP ps -> PTup <$> mapM lowerNoAsP ps
  POrP _ _ -> Left "unexpected or-pattern in this position"
  PAsP _ _ -> Left "as-pattern is not supported in this position"

isIrrefutableSPat :: SPat -> Bool
isIrrefutableSPat = \case
  PVar _ -> True
  PWild -> True
  PRec _ -> True
  PTup ps -> all isIrrefutableSPat ps
  PSig _ _ -> True
  _ -> False

irrefutableLamStmts :: String -> PPat -> Either String [SStmt]
irrefutableLamStmts v p0 =
  case p0 of
    POrP _ _ -> Left "refutable pattern in fn parameter (or-pattern); use 'fn x -> case x of ...'"
    PAsP inner nm -> do
      rest <- irrefutableLamStmts v inner
      pure ([SBind nm [] (SVar v) | nm /= "_"] ++ rest)
    _ -> do
      (sp, asBinds) <- lowerPPatWithAs v p0
      if not (isIrrefutableSPat sp)
        then Left "refutable pattern in fn parameter; use 'fn x -> case x of ...'"
        else Right (SBindPat sp (SVar v) : asBinds)

-- Lower a `PPat` (with no `POrP`) to its exact `SPat` (so `Exhaust.hs` sees
-- the exact constructor/tuple structure) plus `SStmt` bindings for any top-level
-- or nested `pat as name` aliases extracted from `scVar`.
lowerPPatWithAs :: String -> PPat -> Either String (SPat, [SStmt])
lowerPPatWithAs scVar = go id True
  where
    go :: (SPat -> SPat) -> Bool -> PPat -> Either String (SPat, [SStmt])
    go hole irref = \case
      PBase s -> Right (s, [])
      PConP c ps -> do
        let n = length ps
        res <-
          mapM
            ( \(k, p) ->
                let hole' x = hole (PCon c (replicate k PWild ++ [x] ++ replicate (n - k - 1) PWild))
                 in go hole' False p
            )
            (zip [0 :: Int ..] ps)
        Right (PCon c (map fst res), concatMap snd res)
      PTupP ps -> do
        let n = length ps
        res <-
          mapM
            ( \(k, p) ->
                let hole' x = hole (PTup (replicate k PWild ++ [x] ++ replicate (n - k - 1) PWild))
                 in go hole' irref p
            )
            (zip [0 :: Int ..] ps)
        Right (PTup (map fst res), concatMap snd res)
      PAsP inner nm -> do
        (sp, more) <- go hole irref inner
        let bindHere
              | nm == "_" = []
              | irref =
                  let pat = hole (PVar nm)
                   in case pat of
                        PVar v -> [SBind v [] (SVar scVar)]
                        _ -> [SBindPat pat (SVar scVar)]
              | otherwise =
                  let tmp = "$as_v"
                      ext =
                        SCase
                          (SVar scVar)
                          [ (hole (PVar tmp), SVar tmp),
                            (PWild, SApp (SVar "error") (SStrI [SegStr "unreachable as-pattern"]))
                          ]
                   in [SBind nm [] ext]
        Right (sp, bindHere ++ more)
      POrP _ _ -> Left "unexpected or-pattern after expansion"

-- A `case` with guards or as-patterns gives its scrutinee a name. An arm whose
-- guard fails goes on with the arms after it: the rest, a case of its own. A
-- pattern with something to test reaches the rest from two places, so the rest
-- is bound once, as the clauses of a guarded local function are, and in front
-- of the case: inside the arm it would read the arm's names for its own.
--
-- What the unguarded arms before the rest match cannot arrive there. The rest
-- opens with their patterns, as arms that are only there for the coverage check
-- (`coveredArm`).
desugarCase :: Int -> SExpr -> [(PPat, Maybe SExpr, SExpr)] -> Either String SExpr
desugarCase caseOff scrut rawArms = do
  expanded <- concat <$> mapM expandArm rawArms
  pure $
    if and [null asBinds && null mG | (_, asBinds, mG, _) <- expanded]
      then SCase scrut [(sp, b) | (sp, _, _, b) <- expanded]
      else SBlock [SBind scVar [] scrut] (from 0 [] expanded)
  where
    scVar = (if or [True | (_, Just _, _) <- rawArms] then guardedCase else "$case_sc") ++ show caseOff
    expandArm (p, mG, b) = do
      let ps = expandOrP p
      mapM
        ( \p1 -> do
            (sp, asBinds) <- lowerPPatWithAs scVar p1
            pure (sp, asBinds, mG, b)
        )
        ps
    prependStmts [] e = e
    prependStmts ss e = SBlock ss e
    from :: Int -> [SPat] -> [(SPat, [SStmt], Maybe SExpr, SExpr)] -> SExpr
    from i covered arms = case after of
      (sp, asBinds, Just cond, b) : more ->
        let rest = SMark caseOff (from (i + 1) (covered ++ map shape before) more)
            always = isIrrefutableSPat sp
            own = patVars sp ++ concat [case st of SBind n _ _ -> [n]; SBindPat q _ -> patVars q; SUnit _ -> [] | st <- asBinds]
            inside = always && all (`notElem` sFree rest) own
            restName = fallthrough scVar i
            next = if inside then rest else SApp (SVar restName) (SVar "Unit")
            guardedArm = (sp, SCase (prependStmts asBinds cond) [(PCon "True" [], prependStmts asBinds b), (PCon "False" [], next)])
            here = SCase (SVar scVar) (map taken covered ++ map plain before ++ guardedArm : [(PWild, next) | not always])
         in if inside then here else SBlock [SBind restName ["unit#"] rest] here
      _ -> SCase (SVar scVar) (map taken covered ++ map plain before)
      where
        (before, after) = break (\(_, _, mG, _) -> not (null mG)) arms
    plain (sp, asBinds, _, b) = (sp, prependStmts asBinds b)
    shape (sp, _, _, _) = blank sp
    taken sp = (sp, coveredArm)
    -- what a pattern tests, with no names of its own
    blank = \case
      PCon c ps -> PCon c (map blank ps)
      PTup ps -> PTup (map blank ps)
      PInt n -> PInt n
      PStr s -> PStr s
      _ -> PWild

pattern' :: P SPat
pattern' = patConsP >>= either fail pure . lowerNoAsP

patApp :: P SPat
patApp = patAppP >>= either fail pure . lowerNoAsP

patAtom :: P SPat
patAtom = patAtomP False >>= either fail pure . lowerNoAsP

--------------------------------------------------------------------------------
-- Top level
--------------------------------------------------------------------------------

-- A whole file. `program` is what callers run (`parse program path src`);
-- the grammar underneath runs over the gate state (Frontend.Lexer.Gate).
-- `programWith features` is for a file whose default comes from outside it:
-- the project manifest or `--profile=`. The file's own profile line wins.
program :: Parsec Void String [STop]
program = programWith []

programWith :: [String] -> Parsec Void String [STop]
programWith defaults = do
  st <- getParserState
  let path = sourceName (pstateSourcePos (statePosState st))
      enabled = "effects" `elem` defaults || (solSource path && "effects" `elem` profileDefaults "sol")
      initial = Gate {gateEffects = enabled, gateUsed = False, trailingSpace = Nothing}
      ((st', res), gate) = runState (runParserT' programP st) initial
  -- st' still holds the delayed errors the bundle reports; they are raised
  -- again below, once
  setParserState st' { stateParseErrors = [] }
  case res of
    -- a default the file relied on (it has no line of its own and wrote
    -- effect syntax) is recorded in the tops, so later passes see the file's
    -- features the same way whether the file or its project chose them. A
    -- file that wrote none parses to the same tops in any project.
    Right tops
      | not (null defaults), gateUsed gate, Nothing <- declaredProfile tops ->
          pure (TSig "$profile" ([], TCon "$default" [TCon f [] | f <- defaults]) [] : tops)
      | otherwise -> pure tops
    Left bundle -> do
      let errs = bundleErrors bundle
      mapM_ registerParseError (NE.tail errs)
      parseError (NE.head errs)

programP :: P [STop]
programP = sc *> (concat <$> many (layoutDecl <|> coTypeDecl <|> effectFormer <|> try effectDecl <|> ((: []) <$> topDecl) <|> bindingDecls)) <* eof

topDecl :: P STop
topDecl =
  choice
    [ try unsafeModuleDecl,
      try profileDecl,
      coeffectFormer,
      try coeffectDecl,
      evalDecl,
      resultDecl,
      sigDecl,
      structDecl,
      oldRefinedDecl,
      try refinedDecl,
      oldLinearDecl,
      badMultiplicity,
      try typeDecl,
      oldShapeDecl,
      oldShapeFormer,
      try shapeFormer,
      try useDecl,
      try otherAlias,
      try signature
    ]

-- `unsafe program.` / `unsafe module.` — the blanket safety marker.
-- Yesterday's 75 signatures carried zero information: the compiler
-- printed every one itself.  This pragma marks EVERY function in the
-- file unsafe at once (represented as a TSig for the reserved name
-- "$module" carrying the $unsafe marker, so Safety.hs needs no new
-- plumbing).  Per-function sigs remain the STRICT mode: a module
-- packaged under std.* is REFUSED with this pragma (core-only) --
-- library code must state its safe/unsafe line per function.
unsafeModuleDecl :: P STop
unsafeModuleDecl = do
  _ <- lexeme (string "unsafe" <* notFollowedBy (satisfy identChar))
  what <- lexeme (choice (map (\w -> try (string w <* notFollowedBy (satisfy identChar))) ("program" : "module" : profileNames)))
  -- `unsafe base.` is the blanket marker AND the profile declaration in
  -- one line: the $module sig carries the profile as its type, and
  -- `unsafe base, effects.` its features as that type's arguments
  features <- if what `elem` profileNames then profileFeatures else pure []
  dotTerm
  when (what `elem` profileNames) $ setEffects ("effects" `elem` effectiveFeatures what features)
  let carried = if what `elem` profileNames then what else "Unit"
  pure (TSig "$module" ([], TCon carried [TCon f [] | f <- features]) [Just ("$unsafe", SVar "$unsafe")])

-- `profile base.` -- what the program is written against (docs/2026-09-19-PROFILES.md):
-- the surface it may use and the systems it may run on.  Represented as
-- a TSig for the reserved name "$profile" whose type names the profile,
-- so no pass needs a new constructor.  The SYSTEM (bare metal, QOS,
-- posix) is the compiler's --system flag, not the file's business.
profileDecl :: P STop
profileDecl = do
  _ <- lexeme (string "profile" <* notFollowedBy (satisfy identChar))
  name <- lexeme (choice (map (\w -> try (string w <* notFollowedBy (satisfy identChar))) (profileNames ++ featureNames)))
  when (name `elem` featureNames) $
    fail ("`" ++ name ++ "` is a feature, not a language profile: name the profile first (`profile base, " ++ name ++ ".`)")
  features <- profileFeatures
  dotTerm
  -- the file's line decides, in both directions: `profile base.` turns a
  -- project default off. No profile has effects without listing them.
  setEffects ("effects" `elem` effectiveFeatures name features)
  pure (TSig "$profile" ([], TCon name [TCon f [] | f <- features]) [])

-- `, effects` after the language profile: feature add-ons, each known.
profileFeatures :: P [String]
profileFeatures = many $ do
  _ <- symbol ","
  -- `-name` takes a feature the profile has by default away
  minus <- optional (char '-')
  f <- lowerNameRaw
  unless (f `elem` featureNames) $
    fail ("unknown feature `" ++ f ++ "` (known: " ++ unwords featureNames ++ ")")
  pure (maybe f (const ('-' : f)) minus)

-- `coeffect BuildConfig : Config.` — declares a named ambient read-only
-- capability / context value (docs/2026-12-02-EFFECTS-PROPOSAL.md).
coeffectDecl :: P STop
coeffectDecl = gated "coeffect" $ do
  _ <- lexeme (string "coeffect" <* notFollowedBy (satisfy identChar))
  n <- upperName
  _ <- lexeme (char ':' <* notFollowedBy (char ':'))
  t <- foldr1 TArrT <$> tyApp `sepBy1` symbol "->"
  dotTerm
  pure (TCoeffect n t)

-- `effect Process { run : ProcessSpec -> ProcessOutcome, ... }.` — declares
-- a named algebraic effect and its typed operations.
effectDecl :: P [STop]
effectDecl = gated "effect" $ do
  _ <- lexeme (string "effect" <* notFollowedBy (satisfy identChar))
  n <- upperName
  ops <- braces (effectOp `sepBy` symbol ",")
  dotTerm
  pure (effectTops n ops)

-- one operation of an effect: `name : Type`, then optionally its mutation
-- class, `| txn`, `| deferred`, `| observe`, `| compensable (undo)` or
-- `| irreversible` (docs/2026-12-04-MUTATION-CLASSES-AMENDMENT.md, 12.7).
-- The class words mean something only here.
effectOp :: P (String, Ty, Maybe MutClass)
effectOp = do
  op <- pName
  _ <- lexeme (char ':' <* notFollowedBy (char ':'))
  t <- foldr1 TArrT <$> tyApp `sepBy1` symbol "->"
  c <- optional (symbol "|" *> mutClass)
  pure (op, t, c)
  where
    mutClass =
      choice
        [ MTxn <$ keyword "txn",
          MDeferred <$ keyword "deferred",
          MObserve <$ keyword "observe",
          MIrreversible <$ keyword "irreversible",
          MCompensable <$> (keyword "compensable" *> parens pName)
        ]
        <?> "a mutation class: txn, deferred, observe, compensable (undo) or irreversible"

-- the effect, and its classes as a second declaration when any is written
effectTops :: String -> [(String, Ty, Maybe MutClass)] -> [STop]
effectTops n ops =
  TEffect n [(op, t) | (op, t, _) <- ops] : [TOpClass n cs | let cs = [(op, c) | (op, _, Just c) <- ops], not (null cs)]

-- `Process = Effect { run : ProcessSpec -> ProcessOutcome }.` and
-- `BuildEnv = Coeffect BoardConfig.`: the same declarations in the
-- `Name = Former` style of Type, Sig, Struct and Layout
-- (docs/2026-12-04-EFFECT-DECLARATION-SYNTAX.md). Committed once
-- `Name = Effect` is read, so an error inside says what was expected.
effectFormer :: P [STop]
effectFormer = gated "Effect" $ do
  n <- try (upperName <* eqSign <* keyword "Effect")
  ops <- braces (effectOp `sepBy` symbol ",")
  dotTerm
  pure (effectTops n ops)

coeffectFormer :: P STop
coeffectFormer = gated "Coeffect" $ do
  n <- try (upperName <* eqSign <* keyword "Coeffect")
  t <- foldr1 TArrT <$> tyApp `sepBy1` symbol "->"
  dotTerm
  pure (TCoeffect n t)

-- the profile a file declares, from either form
evalDecl :: P STop
evalDecl = do
  e <- statementBody
  expressionTerm
  pure (TEval e)

-- `> e` or `>! e`. `>!` is an IMMEDIATE statement (Sol): realtime effects
-- allowed, no retry. It is an ordinary statement body whose block starts with
-- the binding `$immediate` ('$' cannot occur in a source name); Sol's
-- statement numbering strips it, and every other consumer sees a harmless local.
statementBody :: P SExpr
statementBody = do
  _ <- try (char '>' <* notFollowedBy (oneOf ">="))
  now <- option False (True <$ char '!')
  sc
  e <- block
  pure (if now then SBlock [SBind immediateMarker [] (SInt 0)] e else e)

-- `x = > e.` / `x = >! e.`: a statement whose committed result later
-- statements read as `x` (Sol; docs/2026-11-27-SOL-STATEMENT-RESULTS.md).
-- It is the top-level definition `x = Stmt.result (-1) (fn _ -> e)`: the
-- typed hole gives `x` the type of `e`; Sol numbers it as a statement in
-- file order, fills in the slot, runs `e` once as that statement, and a read
-- of `x` answers the committed value without running `e` again.
resultDecl :: P STop
resultDecl = do
  n <- try (lowerName <* eqSign <* lookAhead (char '>' <* notFollowedBy (oneOf ">=")))
  e <- statementBody
  dotTerm
  pure (TBind n [] [] (SApp (SApp (SVar statementResult) (SInt (-1))) (SLam [resultParam] e)))

-- the builtin behind a statement result, and its thunk's parameter
statementResult, resultParam :: String
statementResult = "Stmt.result"
resultParam = "_$result"

-- the binding that marks a `>!` statement (see evalDecl)
immediateMarker :: String
immediateMarker = "$immediate"

layoutDecl :: P [STop]
layoutDecl = do
  -- committed once `Name = Layout` is read, so a bad field says why
  n <- try (upperName <* eqSign <* keyword "Layout")
  fs <- braces (field `sepBy1` symbol ",")
  dotTerm
  either fail pure (expandLayout n fs)
  where
    field = do
      f <- pName <|> ("_" <$ wildcard)
      _ <- lexeme (char ':')
      t <- upperName
      off <- optional (symbol "@" *> integer)
      pure (f, t, off)

sigDecl :: P STop
sigDecl = try $ do
  n <- upperName
  eqSign
  keyword "Sig"
  fs <- braces (sigField `sepBy1` symbol ",")
  dotTerm
  pure (TSigDef n fs)
  where
    sigField = do
      f <- pName
      mt <- optional (lexeme (char ':') *> (foldr1 TArrT <$> tyApp `sepBy1` symbol "->"))
      pure (f, mt)

-- `Numeric = Struct Arith { add = fn a b -> a + b, zero = 0 }.`
structDecl :: P STop
structDecl = try $ do
  n <- upperName
  eqSign
  keyword "Struct"
  sigs <- many upperName
  fs <- braces (fieldAssign `sepBy1` symbol ",")
  dotTerm
  pure (TStruct n sigs fs)
  where
    fieldAssign = do f <- pName; eqSign; (f,) <$> expr

-- MyMod = use "MyMod#4f2a...".   The spec is a plain (uninterpolated)
-- string: module name, optionally #-pinned to an AST hash.  Resolution,
-- hashing, and namespace splicing happen in Modules.hs at compile time.
useDecl :: P STop
useDecl = do
  a <- upperName <|> lowerNameRaw -- sol writes lowercase aliases (`std = use "..."`)
  eqSign
  _ <- lexeme (try (string "use" <* notFollowedBy (satisfy identChar)))
  spec <- rawString
  dotTerm
  pure (TUse a spec)

rawString :: P String
rawString = lexeme (char '"' *> manyTill (satisfy (/= '"')) (char '"'))

signature :: P STop
signature = do
  n <- (pName <|> upperName <|> lowerNameRaw)
  _ <- lexeme (char ':' <* notFollowedBy (char ':'))
  -- no fallback: a `name :` header that does not parse as a signature is a
  -- parse error at the offending token.  Until 2026-10-02 this backtracked
  -- to `skipTillDot >> pure TSkip`, which DROPPED the signature and let the
  -- body be inferred unannotated -- `f : Int -> Int | junk .` over a body
  -- returning a String compiled and ran (docs/2026-10-02-TOOLING-SEMANTICS-AUDIT.md).
  fullSig n
  where
    fullSig n = do
      mu <- optional (try (lexeme (string "unsafe" <* notFollowedBy (satisfy identChar))))
      parts <- sigPart `sepBy1` symbol "->"
      -- resource bounds after the result type (docs/2026-10-02-RESOURCE-BOUNDS.md):
      --   f : (a : Int) -> Int | work f <= 12 * a + 40 | alloc f <= 16 * a .
      --   map : (a -> b) -> (xs : List a) -> List b | size map <= len xs .
      -- carried as reserved entries ("$work" | "$alloc" | "$size", rhs)
      -- after the per-param list, like the $unsafe marker.  work and alloc
      -- are CHECKED against the derived cost; size (the result's length)
      -- is an ASSUMPTION callers substitute, reported as such.
      bounds <- concat <$> many (pipeSep *> sigClause)
      dotTerm
      let mark = case mu of Just _ -> [Just ("$unsafe", SVar "$unsafe")]; Nothing -> []
      case parts of
        [] -> fail "empty signature"
        -- the $unsafe marker is APPENDED so the per-param precondition
        -- list stays position-aligned (consumers zip with params)
        ps ->
          let params = init ps
              pres' = [ case (mv, mp) of
                          (Just v, Just p) -> Just (v, earlierRefs i v p)
                          _ -> Nothing
                      | (i, (_, mv, mp, _)) <- zip [0 :: Int ..] params ]
              paramEffMarkers =
                [ mkParamMarker i entry
                  | (i, (_, _, _, ecs)) <- zip [0 :: Int ..] params,
                    entry <- ecs
                ]
              ty (t, _, _, _) = t
           in pure (TSig n (map ty params, ty (last ps)) (pres' ++ mark ++ bounds ++ paramEffMarkers))
            where
              mkParamMarker i = \case
                Just ("$coeffect", SVar c) -> Just ("$paramCoeffect", STup [SInt (fromIntegral i), SVar c])
                Just ("$effect", SVar e) -> Just ("$paramEffect", STup [SInt (fromIntegral i), SVar e])
                Just ("$coeffectVar", v) -> Just ("$paramCoeffectVar", STup [SInt (fromIntegral i), v])
                Just ("$effectVar", v) -> Just ("$paramEffectVar", STup [SInt (fromIntegral i), v])
                Just ("$pureCallback", _) -> Just ("$paramPure", SInt (fromIntegral i))
                other -> other
              -- A value predicate may name another parameter of the same
              -- signature, before or after it: `(xs : List a) -> (i : Int |
              -- i < len xs)` or `(i : Int | i < len s) -> (s : String)`. The
              -- name is rewritten to a position marker `$argJ.xs` so the
              -- precondition pass can substitute that argument; the AST
              -- keeps no names for unconstrained parameters. `measure`
              -- conjuncts are left as written (Safety reads them by name),
              -- and so is any signature that names no other parameter,
              -- which keeps every existing contract hash unchanged.
              earlierRefs i own = go
                where
                  earlier = [ (v, j) | (j, (_, Just v, _, _)) <- zip [0 :: Int ..] (init ps), j /= i, v /= own ]
                  go e = case e of
                    SApp (SVar "measure") _ -> e
                    SVar v | Just j <- lookup v earlier -> SVar ("$arg" ++ show j ++ "." ++ v)
                    SVar _ -> e
                    SBin op a b -> SBin op (go a) (go b)
                    SUnary op a -> SUnary op (go a)
                    SApp f a -> SApp (go f) (go a)
                    _ -> e
      where
        sigClause =
          try coeffectClause
            <|> try effectClause
            <|> try pureClause
            <|> try trustedPureClause
            <|> (expr >>= fmap pure . bound)
        coeffectClause = gated "| coeffect" $ do
          _ <- lexeme (string "coeffect" <* notFollowedBy (satisfy identChar))
          coeffectEntry `sepBy1` symbol ","
        coeffectEntry =
          (Just . ("$coeffect",) . SVar <$> try qualUpperName)
            <|> (Just . ("$coeffectVar",) . SStrI . pure . SegStr <$> lowerName)
        -- the built-in `IO` alone is default language (v1.0 Q3, option A);
        -- a named effect needs the feature
        effectClause = gatedUnless ioOnly "| effect" $ do
          _ <- lexeme (string "effect" <* notFollowedBy (satisfy identChar))
          effectEntry `sepBy1` symbol ","
        effectEntry =
          (Just . ("$effect",) . SVar <$> try qualUpperName)
            <|> (Just . ("$effectVar",) . SStrI . pure . SegStr <$> lowerName)
        pureClause = do
          _ <- lexeme (string "pure" <* notFollowedBy (satisfy identChar))
          pure [Just ("$pure", SVar "$pure")]
        -- `| trusted pure`: believed, not checked; trust-listed modules
        -- only (v1.0 Q3, option A1)
        trustedPureClause = do
          _ <- lexeme (string "trusted" <* notFollowedBy (satisfy identChar))
          _ <- lexeme (string "pure" <* notFollowedBy (satisfy identChar))
          pure [Just ("$pure", SVar "$pure"), Just ("$trustedPure", SStrI [])]
        bound e = case e of
          SBin "<=" lhs rhs | Just k <- kindOf lhs -> pure (Just ('$' : k, rhs))
          _ -> fail ("a signature clause is `coeffect ...`, `effect ...`, `pure`, `trusted pure`, or a bound `work/alloc/live/size " ++ n ++ " <= ...`")
        kindOf = \case
          SVar k | k `elem` ["work", "alloc", "live", "size"] -> Just k
          SApp (SVar k) (SVar f) | f == n, k `elem` ["work", "alloc", "live", "size"] -> Just k
          _ -> Nothing
    -- a signature part is a type, optionally precondition-annotated:
    --   (b : Int | b != 0)              -- name the param, constrain its value
    --   (a -> b | effect e)             -- callback param with effect/coeffect clause
    --   (f : a -> b | coeffect c)       -- named callback param with effect/coeffect clause
    sigPart =
      try callbackParam <|> try preParam <|> ((,Nothing,Nothing,[]) <$> tyApp)
    callbackParam = parens $ do
      mv <- optional (try (lowerName <* lexeme (char ':' <* notFollowedBy (char ':'))))
      ts <- tyApp `sepBy1` symbol "->"
      when (length ts < 2) (fail "callback parameter must be a function type")
      ecs <- concat <$> some (pipeSep *> (try cbCoeffectClause <|> try cbEffectClause <|> try cbPureClause))
      pure (foldr1 TArrT ts, mv, Nothing, ecs)
      where
        -- `(a -> b | pure)`: the callback must be pure (v1.0 Q3)
        cbPureClause = do
          _ <- lexeme (string "pure" <* notFollowedBy (satisfy identChar))
          pure [Just ("$pureCallback", SStrI [])]
        cbCoeffectClause = gated "| coeffect" $ do
          _ <- lexeme (string "coeffect" <* notFollowedBy (satisfy identChar))
          ((Just . ("$coeffect",) . SVar <$> try qualUpperName)
            <|> (Just . ("$coeffectVar",) . SStrI . pure . SegStr <$> lowerName))
            `sepBy1` symbol ","
        cbEffectClause = gatedUnless ioOnly "| effect" $ do
          _ <- lexeme (string "effect" <* notFollowedBy (satisfy identChar))
          ((Just . ("$effect",) . SVar <$> try qualUpperName)
            <|> (Just . ("$effectVar",) . SStrI . pure . SegStr <$> lowerName))
            `sepBy1` symbol ","
    preParam = parens $ do
      v <- lowerName
      _ <- lexeme (char ':' <* notFollowedBy (char ':'))
      t <- tyApp
      -- the precondition is optional: `(s : Add)` names a sig-carrier
      -- param in a signature (typed.fpr style) without constraining it
      mp <- optional (pipeSep *> expr)
      pure (t, Just v, mp, [])

tyApp :: P Ty
tyApp = do
  hd <- tyAtom
  -- `T 1 args`: the linear form of T (Frontend.LinearForms)
  lin <- case hd of
    TCon _ [] -> isJust <$> optional (try (lexeme (char '1' <* notFollowedBy (satisfy identChar))))
    _ -> pure False
  rest <- many tyAtom
  let hd' = case hd of TCon n [] | lin -> TCon (linearName n) []; t -> t
  pure $ case hd' : rest of
    [t] -> t
    (TCon n [] : args) -> TCon n args
    (TVarT n : args) -> TVApp n args
    _ -> TOther

tyAtom :: P Ty
tyAtom =
  choice
    [ parens tyParenBody,
      -- module-qualified type names (logic.PT) -- spliced aliases keep
      -- their qualifier, and unsafe-sig suggestions print them
      try (do m <- lowerNameRaw; _ <- char '.'; u <- upperName; pure (TCon (m ++ "." ++ u) [])),
      flip TCon [] <$> upperName,
      TOther <$ wildcard,
      recordTy,
      try (do _ <- char '?'; _ <- char '?'; sc; pure (TCon "??" [])),
      try (do _ <- char '?'; n <- lowerNameRaw; pure (TCon ("?" ++ n) [])),
      TVarT <$> lowerName
    ]
  where
    -- inside parens: a possibly-arrowed, possibly-tupled type
    tyParenBody = do
      -- each tuple element is a full arrow-chain, so types like
      -- (a, (b, c) -> List d) round-trip (the unsafe-sig printer
      -- emits them)
      ts <- tyArrowChain `sepBy1` symbol ","
      pure $ case ts of [t] -> t; _ -> TTup ts
    tyArrowChain = do
      t <- tyApp
      arrows <- many (try (symbol "->") *> tyApp)
      pure (foldr1 TArrT (t : arrows))
    -- a record type: `{ f : T, g : U }`, or `{ f : T | r }` open on the
    -- row variable r (shared across the signature by name).  Until
    -- 2026-10-02 this was not in the grammar: every signature mentioning a
    -- record (13 std modules) was silently dropped and never checked.
    recordTy = braces $ do
      fs <- recField `sepBy` symbol ","
      tl <- optional (pipeSep *> lowerName)
      pure (TRecT fs tl)
    recField = do
      f <- lowerName
      _ <- lexeme (char ':' <* notFollowedBy (char ':'))
      t <- tyArrowChain
      pure (f, t)


-- `Pos = Refine (n : Int | n > 0).`  A refined alias: as a parameter's type
-- the parameter takes the base type and the predicate, as a result type it
-- is a postcondition (Precond.expandRefined). The predicate names only its
-- own binder. (docs/2026-12-05-DECLARATION-FORMERS-AND-REFINEMENTS.md)
refinedDecl :: P STop
refinedDecl = do
  n <- upperName
  eqSign
  _ <- keyword "Refine"
  (v, t, p) <- parens $ do
    v <- lowerName
    _ <- lexeme (char ':' <* notFollowedBy (char ':'))
    t <- tyApp
    _ <- pipeSep
    p <- expr
    pure (v, t, p)
  dotTerm
  pure (TRefine n v t p)

-- `Box a = Type (Box a | Empty).`, and `Handle = Type 1 Int.` for a linear
-- type: the `1` follows the former, so the left of `=` is a name and its
-- parameters in every declaration (decision 4 of
-- docs/2026-12-05-DECLARATION-FORMERS-AND-REFINEMENTS.md). An integer is not
-- a type, so `Type 1 Int` and `Type 1 (A | B)` cannot be read another way.
typeDecl :: P STop
typeDecl = do
  n <- upperName
  params <- many lowerName
  eqSign
  _ <- keyword "Type"
  linear <- linearMark
  cons <-
    parens (conDecl `sepBy1` pipeSep)
      <|> newtypeCon n
  dotTerm
  pure (TType n linear params cons)
  where
    conDecl = do
      c <- upperName
      args <- many tyAtom
      pure (c, args)
    newtypeCon n = do
      args <- some tyAtom
      pure [(n, args)]

-- The linearity mark after a former: nothing, or `1`. Linear is the only
-- multiplicity there is, so any other number is refused (until 25 Dec 2026
-- `T 2 = Type ...` was accepted and meant an ordinary type). topDecl runs
-- typeDecl under `try`, which would lose that refusal, so the words the
-- reader sees come from badMultiplicity, which topDecl tries first.
linearMark :: P Bool
linearMark = do
  mult <- optional integer
  case mult of
    Nothing -> pure False
    Just 1 -> pure True
    Just _ -> fail onlyMultiplicity

onlyMultiplicity :: String
onlyMultiplicity = "the only multiplicity is 1 (linear)"

-- `T = Type 2 (...).`: a number other than 1 where the mark stands. Only
-- the prefix backtracks; once it matches, the error stands.
badMultiplicity :: P STop
badMultiplicity = do
  try $ do
    _ <- upperName
    _ <- many lowerName
    eqSign
    _ <- keyword "Type"
    mult <- integer
    when (mult == 1) empty
  fail onlyMultiplicity

-- `Handle 1 = Type Int.` was the spelling until 25 Dec 2026: the mark stood
-- between the name and its parameters. It is refused with the rewrite, as
-- the old record and refinement spellings are. Only the prefix backtracks;
-- once it matches, the error stands.
oldLinearDecl :: P STop
oldLinearDecl = do
  (n, mult, params) <- try $ do
    n <- upperName
    mult <- integer
    params <- many lowerName
    eqSign
    _ <- keyword "Type"
    pure (n, mult, params)
  let headOf = unwords (n : params)
  if mult /= 1
    then fail onlyMultiplicity
    else
      fail
        ( "a linear type is marked after Type: write `" ++ headOf ++ " = Type 1 ...` (the `"
            ++ unwords (n : "1" : params)
            ++ " = Type ...` form was removed before 1.0)"
        )

coTypeDecl :: P [STop]
coTypeDecl = do
  (n, mult0, params) <- try $ do
    n <- upperName
    mult0 <- optional integer
    params <- many lowerName
    eqSign
    _ <- keyword "CoType"
    pure (n, mult0, params)
  -- a mark in either place: no CoType is linear, whichever spelling asks
  mult1 <- optional integer
  case mult0 <|> mult1 of
    Nothing -> pure ()
    Just 1 -> fail ("linear CoType `" ++ n ++ "` is not supported")
    Just _ -> fail onlyMultiplicity
  cons <-
    parens (conDecl `sepBy1` pipeSep)
      <|> newtypeCon n
  dotTerm
  pure [TType n False params cons, TCoType n]
  where
    conDecl = do
      c <- upperName
      args <- many tyAtom
      pure (c, args)
    newtypeCon n = do
      args <- some tyAtom
      pure [(n, args)]

-- `Point = Record { x : Int, y : Int }.`  A named record. The lookAhead
-- keeps `R = Record.` an alias to a user type named Record.
-- (docs/2026-12-09-RECORD-FORMER.md)
shapeFormer :: P STop
shapeFormer = do
  n <- try (upperName <* eqSign <* keyword "Record" <* lookAhead (symbol "{"))
  fs <- braces (fieldDecl `sepBy1` symbol ",")
  dotTerm
  pure (TShape n fs)
  where
    fieldDecl = do
      f <- pName
      _ <- lexeme (char ':')
      t <- foldr1 TArrT <$> tyApp `sepBy1` symbol "->"
      pure (f, t)

-- The pre-1.0 spellings are refused with the rewrite (S2 of the declaration
-- formers page): `Pos = Type (n : Int | ...)`, `Point = { ... }` and
-- `Point = Shape { ... }` here, `Handle 1 = Type ...` in oldLinearDecl. Only
-- the prefix backtracks; once it matches, the error stands.
oldRefinedDecl :: P STop
oldRefinedDecl = do
  n <- try (upperName <* eqSign <* keyword "Type" <* lookAhead (symbol "(" *> lowerName *> lexeme (char ':')))
  fail ("a refinement is declared with Refine: write `" ++ n ++ " = Refine (...)." ++ "` (the `" ++ n ++ " = Type (x : T | p)` form was removed before 1.0)")

oldShapeDecl :: P STop
oldShapeDecl = do
  n <- try (upperName <* eqSign <* lookAhead (symbol "{"))
  fail ("a record is declared with Record: write `" ++ n ++ " = Record { ... }.` (the bare `" ++ n ++ " = { ... }` form was removed before 1.0)")

-- `Point = Shape { ... }` was the former's name for a day (9 Dec 2026).
oldShapeFormer :: P STop
oldShapeFormer = do
  n <- try (upperName <* eqSign <* keyword "Shape" <* lookAhead (symbol "{"))
  fail ("a record is declared with Record: write `" ++ n ++ " = Record { ... }.` (the `" ++ n ++ " = Shape { ... }` form was removed before 1.0)")

otherAlias :: P STop
otherAlias = do
  a0 <- upperName
  -- `Map 1 = MapLin.`: a name's linear form as an alias (Frontend.LinearForms)
  lin <- isJust <$> optional (try (lexeme (char '1' <* notFollowedBy (satisfy identChar))))
  let a = if lin then linearName a0 else a0
  eqSign
  b <- qualTarget
  dotTerm
  pure (TAlias a b)
  where
    qualTarget =
      try
        ( do
            m <- lowerSegment
            _ <- char '.'
            t <- upperName
            pure (m ++ "." ++ t)
        )
        <|> upperName

bindingDecls :: P [STop]
bindingDecls = do
  n <- pName
  pats <- many (patAtomP False)
  g <- option [] (pipeSep *> guardItem `sepBy1` symbol ",")
  eqSign
  body <- block
  expressionTerm
  let patCombos = mapM expandOrP pats
  mapM
    ( \ps -> do
        sps <- either fail pure (mapM lowerNoAsP ps)
        pure (TBind n sps g body)
    )
    patCombos

-- `pat <- expr` (pattern-match binding) or a boolean condition
guardItem :: P SGuard
guardItem =
  try (GPat <$> pattern' <* symbol "<-" <*> expr)
    <|> (GBool <$> expr)

-- Delimited block (clause body, Sol statement, `then` branch, `(...)`): allows
-- binding statements (`x = e;`, `p = e;`) AND bare `Unit` statements (`e;`).
block :: P SExpr
block = do
  (stmts, e) <- blockItems
  -- Nothing may follow a delimited block with '|'. When it holds a bare
  -- statement, the writer almost always meant that statement for a case arm:
  -- `A -> f; g | B -> h` ends the whole case at the ';'. Say so, in place of
  -- "unexpected '|'" at the next arm.
  stray <- if any isBare stmts then optional (lookAhead pipeSep) else pure Nothing
  case stray of
    Just _ -> fail armStatementMessage
    Nothing -> pure ()
  grouped <- either fail pure (localClauses stmts)
  pure $ if null grouped then e else SBlock grouped e

isBare :: Either a SStmt -> Bool
isBare (Right (SUnit _)) = True
isBare _ = False

armStatementMessage :: String
armStatementMessage =
  "A `;` after a case arm, an `else` branch or a `fn` body ends the whole `case`, `if` or `fn`, "
    ++ "so this `|` has no case to belong to. For several actions in one arm write "
    ++ "`(a; b)`, `a >> b` or `_ = a; b`."

-- Open-right-edge block (`else`, `case` arm, `fn ->`): allows binding
-- statements only, so `x = if c then a else b;` never steals the outer ';'.
bindBlock :: P SExpr
bindBlock = do
  stmts <- many (nameStmt <|> patStmt)
  grouped <- either fail pure (localClauses stmts)
  e <- expr
  pure $ if null grouped then e else SBlock grouped e

blockItems :: P ([Either (String, [String], [SGuard], SExpr) SStmt], SExpr)
blockItems =
  (do st <- nameStmt <|> patStmt; (rest, fin) <- blockItems; pure (st : rest, fin))
    <|> do
      o <- getOffset
      e <- expr
      semi <- optional (symbol ";")
      case semi of
        Nothing -> pure ([], e)
        Just _ -> do
          (rest, fin) <- blockItems
          pure (Right (SUnit (SMark o e)) : rest, fin)

nameStmt :: P (Either (String, [String], [SGuard], SExpr) SStmt)
nameStmt = do
  (n, ps, g) <- try $ do
    n <- pName
    ps <- many lowerName
    g <- option [] (pipeSep *> guardItem `sepBy1` symbol ",")
    eqSign
    pure (n, ps, g)
  o <- getOffset
  e <- expr
  _ <- symbol ";"
  pure (Left (n, ps, g, SMark o e))

patStmt :: P (Either (String, [String], [SGuard], SExpr) SStmt)
patStmt = do
  p <- try (pattern' <* eqSign)
  o <- getOffset
  e <- expr
  _ <- symbol ";"
  pure (Right (SBindPat p (SMark o e)))

-- Local functions with guards (v1.0 decision 2, 27 Nov 2026): consecutive
-- clauses of one local name form one function, as top-level clauses do.
-- Parameters are names, so a clause can only fail by its guards, and the
-- group becomes one clause: each clause's guards as a chain of choices
-- falling through to the next clause, and a trap when none holds.  The rest
-- of a clause with several guard items is bound once, as a local function,
-- so the result grows linearly.
-- A clause's parameter names are its own, as at top level: another clause may
-- give them to other parameters, or use them for something outside.  So where
-- the clauses do not agree on a parameter's name, the merged function calls it
-- by all of them (`a|x`: no source name has a bar) and each clause's name for
-- it is replaced by that one.
localClauses :: [Either (String, [String], [SGuard], SExpr) SStmt] -> Either String [SStmt]
localClauses = go
  where
    go [] = Right []
    go (Right st : rest) = (st :) <$> go rest
    -- an unguarded binding is a binding (a later one of the same name
    -- shadows it); a guarded clause starts a group that takes the clauses
    -- of that name after it, up to and including the first unguarded one
    go (Left (n, ps, [], e) : rest) = (SBind n ps e :) <$> go rest
    go (Left c@(n, _, _, _) : rest) =
      let (clauses, others) = takeGroup n [c] rest
       in (:) <$> group n clauses <*> go others
    takeGroup n acc (Left x@(m, _, g, _) : more)
      | m == n = if null g then (reverse (x : acc), more) else takeGroup n (x : acc) more
    takeGroup _ acc more = (reverse acc, more)
    group n clauses@((_, ps0, _, _) : _)
      | any (\(_, ps, _, _) -> length ps /= length ps0) clauses =
          Left ("the clauses of local function " ++ n ++ " take different numbers of parameters")
      | (p : _) <- concat [ps \\ nub ps | (_, ps, _, _) <- clauses] =
          Left ("a clause of local function " ++ n ++ " has two parameters named " ++ p)
      | otherwise = Right (SBind n params (position (chain (zip [0 :: Int ..] clauses))))
      where
        -- the merged body has one of its own too (Frontend.Traverse.functionKey)
        position = case clauses of
          (_, _, _, SMark o _) : _ -> SMark o
          _ -> id
        params = map merged (transpose [ps | (_, ps, _, _) <- clauses])
        merged names = case nub names of
          [p] -> p
          ps -> until (`Set.notMember` used) (++ "|") (intercalate "|" ps)
        -- a clause may hold a local function whose parameters were merged too
        used = foldMap mentioned (concat [e : map guardExpr gs | (_, _, gs, e) <- clauses])
        guardExpr = \case GBool c -> c; GPat _ x -> x
        chain [] = SApp (SVar "error") (SStrI [SegStr ("no clause of local function " ++ n ++ " holds")])
        chain ((i, (_, ps, gs, e)) : rest) =
          let fallName = fallthrough n i
              shared = length gs > 1 && not (null rest)
              fall = if shared then SApp (SVar fallName) (SVar "Unit") else chain rest
              inner = guards (Map.fromList [(y, p) | (y, p) <- zip ps params, y /= p]) gs e fall
           in if shared then SBlock [SBind fallName ["unit#"] (chain rest)] inner else inner
        guards own [] e _ = renameFree own e
        guards own (GBool c : more) e fall = SCase (renameFree own c) [(PCon "True" [], guards own more e fall), (PCon "False" [], fall)]
        guards own (GPat p x : more) e fall =
          SCase (renameFree own x) [(p, guards (foldr Map.delete own (patVars p)) more e fall), (PWild, fall)]
    group n [] = Left ("empty clause group for " ++ n)

