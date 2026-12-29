-- Resolve structured diagnostics against source context, then render CLI text.
-- The legacy adapter is for old API callers; native/Sol inference bypass it.
--
-- Diagnostics map across the compiler:
--   * `Diagnostic.Syntax` / `Diagnostic.Render` / `Diagnostic.Remark`:
--     structured diagnostics, source-span resolution, and remark rendering.
--   * `Frontend.Diagnostics`: source definition anchors (`bindAnchors`,
--     `evalAnchors`) and legacy string-anchoring compatibility wrapper.
--   * `Compiler.Remarks`: adapts retained native optimization/region facts to
--     `Diagnostic.Remark`.
--   * `Sol.Diagnostic`: Sol runtime/trial stderr buffering and verbose logging.
module Diagnostic.Render
  (Sources,Anchors,LocatedDiagnostic,resolveDiagnostic,diagnosticLocation,locatedSpan,renderLocated,renderSourceDiagnostic,anchorLegacyMessage,legacyDiagnostic) where
import Diagnostic.Syntax
import Source.Span
import Data.List (dropWhileEnd, isPrefixOf)
import Text.Read (readMaybe)
import qualified Data.Map.Strict as M

type Sources=M.Map FilePath String
type Anchors=M.Map String (FilePath,Int)
data LocatedDiagnostic=LocatedDiagnostic Diagnostic (Maybe SourceLocation) (Maybe SourceSpan)
diagnosticLocation :: LocatedDiagnostic -> Maybe SourceLocation
diagnosticLocation (LocatedDiagnostic _ p _)=p
locatedSpan :: LocatedDiagnostic -> Maybe SourceSpan
locatedSpan (LocatedDiagnostic _ _ s)=s

resolveDiagnostic :: Sources -> Anchors -> Diagnostic -> LocatedDiagnostic
resolveDiagnostic sources anchors d=case diagnosticSpan d >>= explicit of
  Just (p,s)->LocatedDiagnostic d (Just p) (Just s)
  Nothing->case diagnosticOwner d >>= (`M.lookup` anchors) of
    Nothing->LocatedDiagnostic d Nothing Nothing
    Just (file,line)->case callSite sources anchors file line d of
     Just (l,c)->at file l c
     Nothing->case diagnosticOffset d >>= point file of
      Just (p,s)->LocatedDiagnostic d (Just p) (Just s)
      Nothing->case tokenPosition sources anchors file line d of
        Just (l,c)->at file l c
        Nothing->LocatedDiagnostic d (Just (AtLine file line)) Nothing
  where
    at file l c=let off=SourceOffset (sum (map ((+1).length) (take (l-1) (lines (M.findWithDefault "" file sources))))+c-1)
                in LocatedDiagnostic d (Just (AtPoint file l c)) (Just (pointSpan file off))
    point file offset=do
      source<-M.lookup file sources
      (l,c)<-offsetPosition source offset
      pure (AtPoint file l c,pointSpan file offset)
    explicit span'=do
      source<-M.lookup (spanFile span') sources
      (l,c)<-offsetPosition source (spanStart span')
      _<-offsetPosition source (spanEnd span')
      if spanEnd span'<spanStart span' then Nothing
        else Just (AtPoint (spanFile span') l c,span')

renderLocated :: LocatedDiagnostic -> String
renderLocated (LocatedDiagnostic d location _)=prefix++diagnosticBody d
  where prefix=case location of
          Just (AtPoint file line col)->file++":"++show line++":"++show col++": "
          Just (AtLine file line)->file++":"++show line++": "
          Nothing->""
renderSourceDiagnostic :: Sources -> Anchors -> Diagnostic -> String
renderSourceDiagnostic sources anchors=renderLocated . resolveDiagnostic sources anchors

-- Old string APIs still accept their historical metadata spelling. Decode it
-- here once; no inference producer or structured renderer inspects prose for
-- owner/offset metadata. Literal marker-looking text in a Diagnostic is text.
anchorLegacyMessage :: Sources -> Anchors -> String -> String
anchorLegacyMessage sources anchors=renderSourceDiagnostic sources anchors . legacyDiagnostic

legacyDiagnostic :: String -> Diagnostic
legacyDiagnostic text=d
  where
    (owner,body)=case text of
      'i':'n':' ':rest | (n,':':' ':more)<-break (==':') rest -> (Just n,more)
      _->(Nothing,text)
    (offset,message)=case body of
      '@':rest | (digits@(_:_),'~':' ':more)<-span (`elem` ['0'..'9']) rest,
                 Just off<-readMaybe digits -> (Just (SourceOffset off),more)
      _->(Nothing,body)
    d=(diagnostic InferenceError offset message) {diagnosticOwner=owner}

-- Until all source nodes retain ranges, old unmarked diagnostics keep their
-- established best-effort token/definition fallback. It is display recovery,
-- never source metadata fed back into inference or checked Core.
tokenPosition :: Sources -> Anchors -> FilePath -> Int -> Diagnostic -> Maybe (Int,Int)
tokenPosition sources anchors file line d=do
  token<-takeWhile (/='@') <$> case diagnosticFact d of
    Just (UnknownName name _) -> Just name
    Just (ArgumentMismatch ctx _ _) -> messageToken ctx
    Just (ConflictingTypes ctx _ _) -> messageToken ctx
    Just (NotAFunction ctx _) -> messageToken ctx
    Just (DeclaredMismatch name _ _) -> Just name
    Just (ArgumentCount ctx _ _) -> messageToken ctx
    _ -> messageToken (diagnosticMessage d)
  tokenFrom sources anchors file line 1 token
  where
    messageToken text=case break (=='\'') text of
      (_, '\'':rest) | (token@(_:_),'\'':_)<-break (=='\'') rest -> Just token
      _ | Just rest<-after "application of " text -> Just (takeWhile tokenChar rest)
        | otherwise->Nothing
    after pattern' text
      | pattern' `isPrefixOf` text=Just (drop (length pattern') text)
      | otherwise=case text of _:rest->after pattern' rest; []->Nothing

-- Intent: the line and column of the call a refuted precondition is about.
-- Such a message has no fact and opens with the callee in backticks
-- ("`small` requires `n < 10`, ...: this call passes `12` for `n`."). Its
-- offset, when it has one, is the statement, branch or arm around the call,
-- not the call. The callee is looked for from there to the end of the
-- definition (from the definition's first line without an offset). A column is
-- given only when it is certain: the one use that is followed by the argument
-- as the message quotes it, or the only use there is. Otherwise the caller
-- falls back to the offset or the line, because a caret on the wrong call is
-- worse than none.
callSite :: Sources -> Anchors -> FilePath -> Int -> Diagnostic -> Maybe (Int,Int)
callSite sources anchors file line d=do
  Nothing<-Just (diagnosticFact d)
  '`':rest<-Just (diagnosticMessage d)
  (token@(_:_),'`':more)<-Just (break (=='`') rest)
  source<-M.lookup file sources
  let (l0,c0)=maybe (line,1) id (diagnosticOffset d >>= offsetPosition source)
      rows=lines source
      end=case [l | (_, (f,l))<-M.toList anchors,f==file,l>l0] of
        []->length rows; ls->minimum ls-1
      uses=[(l,start+1,i+length token) | (l,text)<-zip [l0..end] (drop (l0-1) rows),
        i<-[0..length text-length token],take (length token) (drop i text)==token,
        i+length token>=length text || not (tokenChar (text!!(i+length token))),
        -- standalone, or a module member written `M.name`, from its qualifier
        let start | i>0 && text!!(i-1)=='.' = length (dropWhileEnd tokenChar (take i text))
                  | otherwise=i,
        i==0 || text!!(i-1)=='.' || not (tokenChar (text!!(i-1))),
        l>l0 || start+1>=c0]
      argument=case passed more of
        Just text | (a@(_:_),'`':_)<-break (=='`') text -> Just (filter (/=' ') a)
        _->Nothing
      passed text
        | "passes `" `isPrefixOf` text=Just (drop 8 text)
        | otherwise=case text of _:t->passed t; []->Nothing
      -- the source after a use, to the end of the definition, without spaces,
      -- line ends or the brackets that may open an argument
      after (l,_,stop)=dropWhile (=='(') (filter (`notElem` " \n") (drop stop (rows!!(l-1)) ++ "\n" ++ unlines (take (end-l) (drop l rows))))
      takes a use=a `isPrefixOf` after use && not (any tokenChar (take 1 (drop (length a) (after use))))
  case (argument,uses) of
    (Just a,_) | [(l,c,_)]<-filter (takes a) uses -> Just (l,c)
    (_,[(l,c,_)]) -> Just (l,c)
    _->Nothing

-- The first use of `token` from a line and column on, to the end of the
-- definition that line is in.
tokenFrom :: Sources -> Anchors -> FilePath -> Int -> Int -> String -> Maybe (Int,Int)
tokenFrom sources anchors file line column token=do
  source<-M.lookup file sources
  let end=case [l | (_, (f,l))<-M.toList anchors,f==file,l>line] of
        []->length (lines source); ls->minimum ls-1
      slice=take (end-line+1) (drop (line-1) (lines source))
  -- A standalone occurrence first; then a module member written `M.name`,
  -- reported at the start of its qualifier.
      from i=filter (\c->i>0 || c>=column)
  case [(line+i,c) | (i,text)<-zip [0..] slice,c<-take 1 (from i (wordHits token text))] ++
       [(line+i,c) | (i,text)<-zip [0..] slice,c<-take 1 (from i (qualifiedHits token text))] of
    p:_->Just p; []->Nothing
  where
    wordHits token text=[i+1 | i<-[0..length text-length token],take (length token) (drop i text)==token,
      i==0 || not (identChar (text!!(i-1))),
      i+length token>=length text || not (identChar (text!!(i+length token)))]
    qualifiedHits token text=[start+1 | i<-[1..length text-length token],text!!(i-1)=='.',
      take (length token) (drop i text)==token,
      i+length token>=length text || not (identChar (text!!(i+length token))),
      let start=length (dropWhileEnd identChar (take (i-1) text)),
      start<i-1]
    identChar=tokenChar

tokenChar :: Char -> Bool
tokenChar c=c `elem` ("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.'@" :: String)
