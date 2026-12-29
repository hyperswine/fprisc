-- Intent: The checks of the front end that need its data and not only its text: the
-- code, owner and source point that each producer gives a diagnostic (parser, safety,
-- linearity, inference), what the measure check takes for a parameter, which records
-- contain themselves (`recordChecks`), and the shapes and constraints of the linearity
-- check, down to the table of what each built-in does with a linear value
-- (`primitiveChecks`). What a whole program is told is in tests/conformance.
module Main where
import qualified Diagnostic.Syntax as D
import qualified Diagnostic.Render as R
import qualified Diagnostic.Remark as Remark
import qualified Diagnostic.Suggest as Suggest
import Data.IORef (newIORef)
import Modules (loadModule)
import Source.Span
import Frontend.Parser (program)
import Frontend.Diagnostics (bindAnchors,anchorMsg,parseDiagnostics)
import Infer
import qualified Sol.Infer as Sol
import qualified Sol.Preamble as SolPreamble
import Struct (sigTable,structTable)
import qualified Safety
import Frontend.Linearity
import Frontend.LinearTypes (owners)
import Frontend.Paths (shapeTyTable)
import Frontend.RecordNames (Endless(..),endlessRecords)
import Frontend.Traverse (scopedChildren,sourceGroups,tellApart)
import Frontend.Syntax
import Ownership.Primitives (rowLengths,valuesTaken)
import Ownership.Shape
import qualified Cost
import qualified Core.Syntax as Core
import Ownership.Shape (LShape(..),demandOwnership)
import qualified Data.Set as S
import Text.Megaparsec (parse,errorBundlePretty)
import qualified Data.Map.Strict as M
import Control.Monad (unless,forM_)
import Data.Functor.Const (Const(..))
import Data.List (isInfixOf)

check :: String -> Bool -> IO ()
check message ok=unless ok (error message)

-- The type of a function without a body does not say what becomes of a value of a
-- type that it does not know, so Ownership.Primitives has to say it, for each type
-- variable. One that is not listed there is safe but useless: no linear value may be
-- given to it, and the program's author is told that the compiler does not know why.
primitiveChecks :: IO ()
primitiveChecks = do
  native <- concat <$> mapM (\path -> tops path <$> readFile path) ["core/builtin.fpr","core/prelude.fpr"]
  let sol=tops "the Sol preamble" SolPreamble.prelude
      inTables=[M.toList (builtinLinShapesFor builtinEnv (owners native)),M.toList (builtinLinShapesFor Sol.solBuiltins (owners sol))]
      taken=M.fromListWith max [(name,length (valuesTaken ps r))
              | (name,(ps,r)) <- concat (inTables++[bodiless native,bodiless sol]),name `notElem` ["Ok","Err","Some","None","Cons","Nil","error"]]
      missing=[name++": "++show n | (name,n) <- M.toList taken,n>0,M.lookup name rowLengths/=Just n]
      -- programs that use this one write its signature themselves (tests/base/inbox.fpr)
      declaredByPrograms=["Sys.spawnInbox"]
      stale=[name | name <- M.keys (rowLengths `M.difference` taken),name `notElem` declaredByPrograms]
  check ("Ownership.Primitives has no row for these, or one for another number of type variables: "++show missing) (null missing)
  check ("Ownership.Primitives has rows for what is not a function without a body: "++show stale) (null stale)
  where
    tops path source=either (error . errorBundlePretty) id (parse program path source)
    -- the signatures that no definition goes with
    bodiless ts=M.toList (liSigs (buildLinInfo ts) `M.withoutKeys` S.fromList [n | TBind n _ _ _ <- ts])

-- A record's name is written out as its fields, so a record that contains itself has no
-- end. Each case lists the records that are reported, with the field that leads back and
-- the other records on the way. The program after them is told only that, natively and in
-- Sol, at the line of the declaration, although its `label` is wrong as well.
recordChecks :: IO ()
recordChecks = do
  forM_ [("in a field","P = Record { n : Int, own : P }.",[("P","own",[])]),
         ("in a list","Dir = Record { name : String, subs : List Dir }.",[("Dir","subs",[])]),
         ("in a tuple","P = Record { both : (Int, P) }.",[("P","both",[])]),
         ("in what a function gives","P = Record { next : Int -> P }.",[("P","next",[])]),
         ("in what a function takes","P = Record { on : P -> Int }.",[("P","on",[])]),
         ("in a record that is written out","P = Record { in : { p : List P } }.",[("P","in",[])]),
         ("in the argument of a generic type","P = Record { by : Table Int P }.\nTable k v = Type (Table (List (k, v))).",[("P","by",[])]),
         ("through another, which then has an end","A = Record { b : B }.\nB = Record { as : List A }.",[("A","b",["B"])]),
         ("in the order of the declarations","B = Record { as : List A }.\nA = Record { b : B }.",[("B","as",["A"])]),
         ("the shortest way","A = Record { far : B, near : C }.\nB = Record { c : C }.\nC = Record { a : A }.",[("A","near",["C"])]),
         ("two circles through one record","A = Record { b : B, own : A }.\nB = Record { a : A, own : List B }.",[("A","own",[]),("B","own",[])]),
         ("a type of its own on the way","Item = Record { menu : Menu }.\nMenu = Type (Closed | Open (List Item)).",[]),
         ("a constructor around it","Dir = Type (Dir { subs : List Dir }).",[]),
         ("one record used many times","P = Record { x : Int }.\nL = Record { a : P, b : P }.\nM = Record { a : L, b : List L, p : P }.",[])] $ \(what,src,want) -> do
    let found=[(endlessName e,endlessField e,endlessThrough e) | e<-endlessRecords (tops src)]
    check ("a record that contains itself: "++what++" "++show found) (found==want)
  let src=unlines ["size = 1.","Dir = Record { name : String, subs : List Dir }.","label : Dir -> String .","label d = d.name + size."]
      tree=tops src
  forM_ [inferTopsResult Nothing aotProf (sigTable tree) (structTable tree) tree,Sol.inferResult (sigTable tree) (structTable tree) tree] $ \result ->
    case map (R.renderSourceDiagnostic (M.singleton "records.fpr" src) (bindAnchors "records.fpr" src tree)) (inferenceDiagnostics result) of
      [told] -> check ("a record that contains itself is told at its declaration: "++told)
        ("records.fpr:2: the record Dir contains itself, in field subs: " `isInfixOf` told && "`Dir = Type (Dir { ... }).`" `isInfixOf` told)
      told -> error ("a record that contains itself is told alone: "++show told)
  where tops src=either (error . errorBundlePretty) id (parse program "records.fpr" src)

parserChecks :: IO ()
parserChecks = do
  let path = "imported/λ.fpr"
      refused code prefix suffix = do
        let src = prefix ++ suffix
        case parse program path src of
          Right _ -> error ("accepted broken syntax: " ++ src)
          Left bundle -> case parseDiagnostics path src bundle of
            ([d],human) -> do
              check ("wrong parser kind: " ++ show d) (D.diagnosticCode d == code)
              check ("wrong insertion point: " ++ show d)
                (D.diagnosticSpan d == Just (pointSpan path (SourceOffset (length prefix))))
              check "CLI and editor share the message" (D.diagnosticMessage d `isInfixOf` human)
              check "the CLI shows the source" (path `isInfixOf` human && "^" `isInfixOf` human)
              pure human
            _ -> error "unexpected diagnostic count"
  -- The caret belongs to the side without the binding, in either order.
  _ <- refused D.ParseError "f x = case x of Some a | " "None -> a."
  _ <- refused D.ParseError "f x = case x of " "None | Some a -> a."
  let quoted = "main = print \"λ#🙂\""
  forM_ ["","\n","  # comment\r\n# more\n\n"] $ \suffix -> do
    text <- refused D.MissingPeriod quoted suffix
    check "explain a missing period after a string"
      ("I expected a period to end this top-level expression. Add a period (.) after the closing quote." `isInfixOf` text
       && not ("expecting " `isInfixOf` text))
    check "suggested edit parses" (either (const False) (const True) (parse program path (quoted ++ "." ++ suffix)))
  _ <- refused D.MissingPeriod "first = 2.\nmain =\n  first + 2" "\n"
  _ <- refused D.MissingPeriod "> print 42" " # end"
  _ <- refused D.MissingElse "main = if True then 1" "."
  _ <- refused D.MissingThen "main = if True " "else 2."
  _ <- refused D.MissingClosingParen "main = (1 + 2" "."
  _ <- refused D.MissingClosingQuote "main = print \"unclosed" ""
  _ <- refused D.MissingClosingBrace "main = {x = 3" "."
  _ <- refused D.MissingClosingBracket "main = [1,2" "."
  _ <- refused D.MissingClosingBracket "main = ([1,2" ")."
  _ <- refused D.MissingPeriod "answer = 42" "\nmain = print answer."
  -- a step with no `;`: the parser stops a line later, the message points at the step
  semi <- refused D.MissingSemicolon "main =\n  x = 1" "\n  print x."
  check "a missing semicolon is not a list of tokens" (not ("expecting " `isInfixOf` semi))
  _ <- refused D.MissingSemicolon "f x =\n  y = x + 1" "  \n  z = y * 2;\n  z.\nmain = print (f 2)."
  _ <- refused D.MissingSemicolon "one = 1.\nmain =\n  x = one;\n\n  y = 2" "\n  print (x + y)."
  _ <- refused D.MissingPeriod quoted " # note\r\n\nnext : Int.\nnext = 1."
  _ <- refused D.ParseError "answer = 42\nmain " "= ."
  -- The raw parse families of the 29 December audit. Each used to be
  -- "unexpected X, expecting ..." with a list of tokens.
  bar <- refused D.MissingCaseBar "f x = case x of 1 -> \"one\" " "_ -> \"many\".\nmain = print (f 1)."
  check "a missing case bar says where it goes" ("Add `|` here." `isInfixOf` bar && not ("expecting " `isInfixOf` bar))
  -- the pattern was read as an argument: the bar goes before it, not at the `->`
  _ <- refused D.MissingCaseBar "f x = case x of Some a -> a " "None -> 0.\nmain = print (f None)."
  -- two places fit, so none is suggested and the caret stays where the parser stopped
  two <- refused D.MissingCaseBar "f x = case x of 1 -> g Some y " "-> y | _ -> 0.\nmain = print (f 1)."
  check "an uncertain case bar is not placed" (not ("Add `|` here." `isInfixOf` two))
  _ <- refused D.WrongArrow "main = print (List.map (fn x " "=> x + 1) [1])."
  escape <- refused D.UnknownEscape "main = print \"a\\" "qb\"."
  check "a bad escape lists the ones there are" ("`\\q`" `isInfixOf` escape && "`\\xHH`" `isInfixOf` escape)
  _ <- refused D.BadName "" "__x = 1.\nmain = print __x."
  _ <- refused D.MissingClosingBracket "main = xs = [1, 2, 3" "; print xs."
  -- a signature with no period fails in the lexer's own words at its `:`
  _ <- refused D.MissingPeriod "add : Int -> Int -> Int" "\nadd a b = a + b.\nmain = print (add 1 2)."
  _ <- refused D.ParseError "main = 1 + " "."
  pure ()

main :: IO ()
main=do
  cache <- newIORef M.empty
  cycleResult <- loadModule cache [] "tests/cases/module-cycle/entry.fpr"
  check "show only the closed import cycle in import order" $ case cycleResult of
    Left why -> why == "I can't load `first.fpr` because its imports form a cycle: first.fpr → second.fpr → first.fpr"
    Right _ -> False
  parserChecks
  primitiveChecks
  recordChecks
  let remark=Remark.Remark "owner" Remark.RecursiveGroup (Remark.TypeSpecializationFallback "quote\"\n\\🙂")
      projected=Remark.toDiagnostic remark
      encoded=Remark.renderJSON M.empty M.empty remark
  check "remarks are advisory structured diagnostics"
    (D.diagnosticSeverity projected==D.Note && D.diagnosticCode projected==D.OptimizationRemark D.TypeSpecRemark)
  check "unknown remark locations stay unknown and JSON escapes controls"
    ("\"file\":null" `isInfixOf` encoded && "quote\\\"\\u000a\\\\🙂" `isInfixOf` encoded)
  check "remark visibility is independent of codegen"
    (not (Remark.selected Remark.Off remark) && Remark.selected Remark.Hot remark
      && not (Remark.selected Remark.Hot remark {Remark.heat=Remark.Cold})
      && not (Remark.selected Remark.Hot (Remark.Remark "owner" Remark.ReceiveLoop Remark.ReceiveRegionPlaced)))
  let src="helper =\n  value = \"λ🙂\";\n  value.\n"
      offset=SourceOffset (length "helper =\n  value = ")
      sources=M.singleton "unicode.fpr" src
      anchors=M.singleton "helper" ("unicode.fpr",1)
      d=D.inDefinition "helper" (D.diagnostic D.TypeMismatch (Just offset) "checked failure")
      located=R.resolveDiagnostic sources anchors d
  check "decoded-character offset resolves" (R.diagnosticLocation located==Just (AtPoint "unicode.fpr" 2 11))
  check "resolved point span retains exact offset" (R.locatedSpan located==Just (pointSpan "unicode.fpr" offset))
  check "structured renderer preserves the old CLI spelling"
    (R.renderLocated located==anchorMsg sources anchors (D.renderLegacyDiagnostic d))
  let literal=D.inDefinition "helper" (D.diagnostic D.InferenceError Nothing "@999~ in other: literal text")
  check "prose cannot forge an owner or offset" (R.renderSourceDiagnostic sources anchors literal=="unicode.fpr:1: in helper: @999~ in other: literal text")
  check "unknown owners do not expose coordinate machinery"
    (R.renderSourceDiagnostic M.empty M.empty d=="in helper: checked failure")
  check "invalid offsets are not resolved beyond the source"
    (offsetPosition src (SourceOffset (-1))==Nothing && offsetPosition src (SourceOffset (length src+1))==Nothing)
  check "Unicode counts characters" (offsetPosition "λ🙂x\n" (SourceOffset 2)==Just (1,3))
  let explicit=literal {D.diagnosticSpan=Just (SourceSpan "unicode.fpr" offset (SourceOffset (offsetCharacters offset+4)))}
  check "an explicit range owns its source location" (R.diagnosticLocation (R.resolveDiagnostic sources M.empty explicit)==Just (AtPoint "unicode.fpr" 2 11))
  let safetyTops=[TBind "self" [PVar "x"] [] (SApp (SVar "self") (SVar "x"))]
      safety=Safety.checkSafety S.empty S.empty safetyTops []
      safetyErrors=Safety.safetyDiagnostics safety
      (legacySafety,_)=Safety.safetyCheck S.empty S.empty safetyTops []
  check "safety producer retains code and owner"
    (not (null safetyErrors) && all (\x -> D.diagnosticCode x==D.SafetyError && D.diagnosticOwner x==Just "self") safetyErrors)
  check "safety compatibility text is preserved"
    (legacySafety==["self is unsafe (recursive) but has no explicit `self : unsafe ...` signature"])
  let trustedSelf=Safety.safetyDiagnostics (Safety.checkSafety S.empty (S.singleton "self") safetyTops [])
  check "trusted (prelude/std) recursion must still be declared"
    (any (\x -> D.diagnosticCode x==D.SafetyError && D.diagnosticOwner x==Just "self") trustedSelf)
  let taintSource="helper : unsafe Int -> Int.\nhelper n = helper n.\nuser n = helper n.\n"
      taintTops=either (error . errorBundlePretty) id (parse program "taint.fpr" taintSource)
      taintOwners ns=[D.diagnosticOwner x | x <- Safety.safetyDiagnostics (Safety.checkSafety S.empty ns taintTops [])]
  check "a trusted marked function still does not taint its caller"
    (Just "user" `elem` taintOwners S.empty && not (Just "user" `elem` taintOwners (S.singleton "helper")))
  -- A block can make a function that calls itself in these ways, and each marks
  -- the function around it. The computed ones are the shapes that
  -- Desugar.Typed.tieInitializer accepts.
  let localOwners source=[owner | x <- Safety.safetyDiagnostics (Safety.checkSafety (S.singleton "prim") S.empty tops []), Just owner <- [D.diagnosticOwner x]]
        where tops=either (error . errorBundlePretty) id (parse program "local.fpr" source)
      inBlock statements="f k =\n  "++statements++";\n  k.\n"
      again="(fn n -> go (n + 1))"
      stop="(fn n -> n)"
  forM_ [("parameters","go n = go (n + 1)"),("a lambda","go = fn n -> go (n + 1)"),
         ("a lambda that reuses an earlier local's name","go = 1; go = "++again),
         ("a branch","go = if k == 0 then "++again++" else "++stop),("an arm","go = case k of 0 -> "++stop++" | _ -> "++again),
         ("the end of a block","go = (u = k; "++again++")"),("the end of a sequence","go = (prim k >> "++again++")"),
         ("inside another expression","g = List.map (fn x -> go = "++again++"; go x) [k]"),
         ("the enclosing function under its own name","f = f (k + 1)")] $ \(what,statements) ->
    check ("recursion in a block is seen: "++what) (localOwners (inBlock statements)==["f"])
  forM_ [("an earlier local","go = 1; go = if k == 0 then "++again++" else go"),("a parameter","k = if k == 0 then (fn n -> k) else k"),
         ("a primitive","prim = if k == 0 then (fn n -> prim (n + 1)) else prim"),("a value","e = 1; e = e + 1"),
         ("its own parameter","go = fn go -> go + 1"),("a later local","go = fn n -> (go = n; go)"),
         ("a right side refused later","xs = 1 :: xs; r = { g = fn n -> r.g n }")] $ \(what,statements) ->
    check ("no recursion where the name means something else: "++what) (null (localOwners (inBlock statements)))
  check "a value can use a top-level definition of its name"
    (null (localOwners ("go n = n.\n"++inBlock ("go = if k == 0 then "++again++" else go"))))
  let measureSource="loop : (n : Int | measure n) -> Int.\nloop n = loop n.\n"
      measureTops=either (error . errorBundlePretty) id (parse program "measure.fpr" measureSource)
      measures=Safety.safetyDiagnostics (Safety.checkSafety S.empty S.empty measureTops [])
  check "measure refusals are structured at their producer"
    (any (\x -> D.diagnosticCode x==D.MeasureError && D.diagnosticOwner x==Just "loop") measures)
  -- A measure is over parameters. A name the body, a guard or another clause
  -- gives to something else is not one of them, whatever it is spelled.
  let measured source=null [() | x <- Safety.safetyDiagnostics (Safety.checkSafety S.empty S.empty
        (either (error . errorBundlePretty) id (parse program "measure.fpr" source)) []), D.diagnosticCode x==D.MeasureError]
      down body="f : (n : Int | measure n) -> Int .\nf n | n <= 0 = 0.\nf n = "++body++".\n"
      list body="f : (xs : List Int | measure xs) -> Int .\nf xs = case xs of [] -> 0 | y :: rest -> "++body++".\n"
      two clauses="f : (n : Int | measure n) -> Int -> Int .\n"++clauses
  forM_ [("an arm",down "case n + 5 of 0 -> 0 | n -> f (n - 1)"),("a lambda",down "(fn n -> f (n - 1)) (n + 5)"),
         ("a tuple pattern",down "case (n + 5, 0) of (n, m) -> f (n - 1)"),("a record pattern",down "case { n = n + 5 } of { n } -> f (n - 1)"),
         ("a list pattern",down "case [n + 5] of [] -> 0 | n :: r -> f (n - 1)"),("a local function's parameter",down "g n = f (n - 1); g (n + 5)"),
         ("a local value",down "n = n + 5; f (n - 1)"),("a block pattern",down "(n, m) = (n + 5, 0); f (n - 1)"),
         ("interpolation in an arm",down "case n + 5 of 0 -> 0 | n -> strlen \"{f (n - 1)}\""),
         ("a guard pattern","f : (n : Int | measure n) -> Int .\nf n | n <= 0 = 0.\nf n | n <- n + 5 = f (n - 1).\nf n = 0.\n"),
         ("the rest of a list, bound again",list "rest = y :: xs; f rest"),("the rest of a list, as a parameter",list "(fn rest -> f rest) xs"),
         ("a list with the measured one's name",list "case y :: xs of [] -> 0 | xs -> f xs"),
         ("a pattern for the whole value","f : (s : _ | measure s) -> Int .\nf s = case s of (t : Num) -> f t.\n"),
         ("another parameter",two "f n k | n <= 0 = k.\nf k n | n > 0 = f (n - 1) (n + 1).\nf n k = 0.\n"),
         ("a helper called and2","and2 a b = True.\nf : (n : Int | measure n) -> Int .\nf n | and2 (n > 0) True = f (n - 1).\nf n = 0.\n")] $ \(what,source) ->
    check ("a measure does not take the name for the parameter: "++what) (not (measured source))
  forM_ [("the parameter",down "f (n - 1)"),("a rebinding after the call",down "r = f (n - 1); n = r; n"),("a rebinding in another arm",down "case n of 1 -> (n = 0; n) | _ -> f (n - 1)"),
         ("the rest under the list's name","f : (xs : List Int | measure xs) -> Int .\nf xs = case xs of [] -> 0 | _ :: xs -> 1 + f xs.\n"),
         ("the rest of the rest",list "case rest of [] -> 0 | _ :: rest -> f rest"),
         ("a local with the function's name",down "r = f (n - 1); f = fn n -> n; f (r + 5)"),
         ("a parameter with the function's name","f : (n : Int | measure n) -> (Int -> Int) -> Int .\nf n f = f (n + 1).\n"),
         ("a first clause with other names","f : (n : Int | measure n) -> Int -> Int .\nf a b | a <= 0 = b.\nf n k = f (n - 1) k.\n"),
         ("the precondition under a clause's name","f : (n : Int | n >= 0 and measure n) -> Int -> Int .\nf n k | k > 0 = f (n - 1) k.\nf n k = k.\n")] $ \(what,source) ->
    check ("a measure finds the parameter: "++what) (measured source)
  check "a call in a guard owes the measure too" (measured "f : (n : Int | measure n) -> Int .\nf n | n <= 0 = 0.\nf n | f (n - 1) > 3 = 1.\nf n = n.\n"
    && not (measured "f : (n : Int | measure n) -> Int .\nf n | f (n + 1) > 0 = 1.\nf n = 0.\n"))
  check "an earlier guard of two comparisons says nothing about either"
    (not (measured "f : (n : Int | measure n) -> Bool -> Int .\nf n b | n <= 0 and b = 0.\nf n b = f (n - 1) b.\n"))
  check "ownership constraints are not string markers"
    (demandOwnership (LVar "a") "unused"==[RequireUnrestricted "a"]
     && demandOwnership LL "\1literal"==[Violation Nothing "\1literal"])
  let ownedRecord=LRecS [("keep",LU),("owned",LL)] False
      projectionInfo=(buildLinInfo []) {liSigs=M.singleton "project" ([ownedRecord],LU)}
      projection=[TBind "project" [PVar "r"] [] (SMark 7 (SProj (SVar "r") ["keep"]))]
      projectionErrors=linearityDiagnostics (checkLinearity projectionInfo projection)
  check "linearity diagnostics retain nested statement points"
    (any (\x -> D.diagnosticCode x==D.LinearityError && D.diagnosticOwner x==Just "project" && D.diagnosticOffset x==Just (SourceOffset 7)) projectionErrors)
  let genericInfo=(buildLinInfo []) {liSigs=M.fromList [("dup",([LVar "a"],LTupS [LVar "a",LVar "a"])),("wrap",([LVar "b"],LU))]}
      generic=[TBind "dup" [PVar "x"] [] (STup [SVar "x",SVar "x"]),
               TBind "wrap" [PVar "y"] [] (SApp (SVar "dup") (SVar "y"))]
      checkedGeneric=checkLinearity genericInfo generic
  check "typed unrestricted obligations propagate through the fixpoint"
    (null (linearityDiagnostics checkedGeneric) && M.lookup "dup" (linearityConstraints checkedGeneric)==Just ["a"] && M.lookup "wrap" (linearityConstraints checkedGeneric)==Just ["b"])
  -- each side of a comparison is asked to be plain data, and callers of a function
  -- that compares its parameters are asked the same; other operators ask nothing
  let given shapes=(buildLinInfo []) {liSigs=M.singleton "f" (shapes,LU)}
      combining op shapes=checkLinearity (given shapes) [TBind "f" [PVar "x",PVar "y"] [] (SBin op (SVar "x") (SVar "y"))]
      refusedFor op shapes=length (linearityDiagnostics (combining op shapes))
  check "comparisons take no linear value, on either side"
    (and [refusedFor op [LL,LU]==1 && refusedFor op [LU,LL]==1 && refusedFor op [LU,LU]==0 | op<-["==","!="]] && refusedFor "+" [LL,LL]==0)
  check "a function that compares its parameters says so to its callers"
    (M.lookup "f" (linearityConstraints (combining "==" [LVar "a",LVar "a"]))==Just ["a"]
     && M.lookup "f" (linearityConstraints (combining "<" [LVar "a",LVar "a"])) `elem` [Nothing,Just []])
  let shadowInfo=(buildLinInfo [])
        {liSigs=M.fromList [("key",([LU],LL)),("reuse",([LVar "k"],LU))],
         liUnres=M.singleton "reuse" ["k"]}
      shadowCall=SApp (SVar "reuse") (SApp (SVar "key") (SInt 0))
      (localErrors,_,_)=linExpr shadowInfo (M.singleton "key" LU) shadowCall
      (globalErrors,_,_)=linExpr shadowInfo M.empty shadowCall
  check "a local callback cannot inherit a same-named global's owned result"
    (null localErrors && not (null globalErrors))
  let (_,localErrorCount,_)=linExpr shadowInfo (M.fromList [("error",LU),("owned",LL)])
        (SApp (SVar "error") (SVar "owned"))
  check "a local error callback is not the diverging builtin"
    (localErrorCount==Just (M.singleton "owned" 1))
  let costProg=M.fromList [("leaf",([],Core.CInt 0)),
                          ("bounded",([],Core.CVar "leaf")),
                          ("unrelated",([],Core.CVar "unrelated"))]
      allCosts=Cost.costProgram M.empty M.empty costProg
      selectedCosts=Cost.costProgramFor (S.singleton "bounded") M.empty M.empty costProg
  check "selected cost equations retain dependencies and exclude unrelated functions"
    (M.keysSet selectedCosts==S.fromList ["bounded","leaf"]
     && selectedCosts==M.restrictKeys allCosts (M.keysSet selectedCosts))
  let names=["chain"++show i | i<-[0::Int ..90]]
      signatures=M.fromList [(name,([LVar "a"],LTupS [LVar "a",LVar "a"])) | name<-names]
      chain=TBind (head names) [PVar "x"] [] (STup [SVar "x",SVar "x"])
        :[TBind next [PVar "x"] [] (SApp (SVar previous) (SVar "x")) | (previous,next)<-zip names (tail names)]
      chainInfo=(buildLinInfo []) {liSigs=M.insert "owned" ([LL],LTupS [LL,LL]) signatures}
      chainResult=checkLinearity chainInfo (chain++[TBind "owned" [PVar "t"] [] (SApp (SVar (last names)) (SVar "t"))])
  check "long chains cannot return incomplete ownership evidence"
    (all (\name -> M.lookup name (linearityConstraints chainResult)==Just ["a"]) names
     && any ((==Just "owned").D.diagnosticOwner) (linearityDiagnostics chainResult))
  -- a definition is checked again when one that it uses gains a constraint
  check "constraints reach the definitions written before the one that makes them"
    (all (\name -> M.lookup name (linearityConstraints (checkLinearity chainInfo (reverse chain)))==Just ["a"]) names)
  check "what one of two values may own is asked of both"
    (demandOwnership (joinLShape (LVar "a") (LCon "Box" False [LVar "b"])) "twice"==[RequireUnrestricted "a",RequireUnrestricted "b"]
     && demandOwnership (joinLShape (LVar "a") LL) "twice"==[Violation Nothing "twice"]
     && joinLShape LU LU==LU)
  check "a part of an owner whose shape is not known is owned"
    (M.lookup "x" (bindingsL [LTupS [LVar "x",LU]] [LL])==Just LL && M.lookup "x" (bindingsL [LTupS [LVar "x",LU]] [LU])==Just LU)
  -- A type is as linear as what its fields hold, however far down and whatever it is
  -- declared as. What a function takes or gives back is not held, nor is what the
  -- actor behind a handle takes; a request is, since it has to be answered once.
  let heldTops=either (error . errorBundlePretty) id (parse program "held.fpr" (unlines
        ["Box = Type 1 (Box Int).","W = Type (W Int Box).","Around = Type (Around (List W)).","Both a = Type (Both a W).",
         "Tree = Type (Leaf | Node Tree Box Tree).","Even = Type (Zero | Even Odd).","Odd = Type (Odd Even W).",
         "Named = Record { w : W, n : Int }.","Alias = W.","Asked = Type (Asked (Reply Int)).",
         "Maker = Type (Maker (Int -> W)).","User = Type (User (W -> Int)).","Post = Type (Post (Actor W)).",
         "Plain a = Type (Plain a (List Int)).","Loop = Type (End | Loop Loop Int).","Own = Type 1 (Own W)."]))
      shapeAs name=case parse program "type.fpr" ("f : ("++name++") -> Int.\n") of
        Right [TSig _ ([t],_) _] -> shapeOfTyIn (owners heldTops) (shapeTyTable heldTops) t
        _ -> error ("not a type: "++name)
  forM_ ["Box","W","Around","Both Int","Tree","Even","Odd","Named","Alias","Asked","Own","List W","(Int, W)","Result W String","Both (Both Int)"] $ \name ->
    check ("a type that holds an owner is linear: "++name++" "++show (shapeAs name)) (hardLin (shapeAs name))
  forM_ ["Maker","User","Post","Plain Int","Plain (List Int)","Loop","List Int","Actor W","W -> Int","List (Int -> W)"] $ \name ->
    check ("a type that holds none is plain: "++name++" "++show (shapeAs name)) (not (isLin (shapeAs name)))
  check "a generic type is as linear as what it is used at, besides what it holds"
    (hardLin (shapeAs "Plain Box") && isLin (shapeAs "Plain a") && not (hardLin (shapeAs "Plain a")) && hardLin (shapeAs "Both a"))
  -- the reason stands with the error, since nothing in such a type's own name says it
  check "an error about such a value names the field's owner"
    (map (\f -> case f of Violation _ why -> why; _ -> "") (demandOwnership (shapeAs "Around") "used twice")
      ==["used twice; `Around` is linear because a field of it holds a `Box`"])
  -- A statement that uses a name more than once has a type for each use, found by
  -- the order they are in. A second copy of the definition gives each use a name of
  -- its own, as long as `same`, to compare with.
  forM_ [("arguments","f = pair (same 1) (same (1, 2))."),("a head","f = same same (same (1, 2))."),
         ("a pipeline","f = same (1, 2) |> same same |> first |> same."),("a sequence","f = same 1 >> same (1, 2)."),
         ("a list's parts","f = same (1, 2) :: same [same (same 3, 4)]."),("a result's pipeline","f = same (Ok 1) |>? same (fn n -> Ok (n, n))."),
         ("conditions","f = same True and same False or first (same (True, 1))."),("arithmetic","f = same 1 + same 4 * first (same (2, 3))."),
         ("a comparison","f = first (same (1, 2)) < same 3."),("an equality","f = same (1, 2) == (same 1, same 2)."),
         ("a tuple and a list","f = ([same 3, same 4], same (1, 2))."),("a record","f = { a = same 1, b = same (1, 2) }."),
         ("an update","f = fn r -> { r | b = same (1, 2), a = same 5 }."),("a projection","f = pair (same { a = 1 }).a (same (1, 2))."),
         ("interpolation","f = \"{same 1} {same (1, 2)}\"."),("a case","f = case pair (same 1) (same (1, 2)) of (a, b) -> pair (same b) (same a)."),
         ("a condition's branches","f = if first (same (True, 1)) and same True then same 1 else same 2."),("negation","f = pair (not (same True)) (-(first (same (1, 2))))."),
         ("delayed values","f = pair (force (delay (same 1))) (same (1, 2))."),
         ("guards","f n | same n > 0 and first (same (n, n)) > 1 = same n.\nf n | (a, b) <- same (n, n), c <- same n = a + b + c.\nf n = same n.")] $ \(what,definition) -> do
    let own="same":["sam"++show i | i<-[1::Int ..9]]
        given=unlines (["pair a b = (a, b).","first p = case p of (a, b) -> a."]++[name++" x = x." | name<-own])
        renamed names@(name:later) text=case text of
          's':'a':'m':'e':rest -> name++renamed later rest
          c:rest -> c:renamed names rest
          [] -> []
        renamed [] text=text
        inferred text=let tree=either (error . errorBundlePretty) id (parse program "uses.fpr" (given++text))
                      in inferTopsResult Nothing aotProf (sigTable tree) (structTable tree) tree
        (plain,named)=(inferred definition,inferred (renamed (drop 1 own) definition))
        clausesOf r=concat [cs | ("f",cs)<-sourceGroups (inferenceTops r)]
        visited mark expression=case expression of
          SMark nth (SVar v) | nth<0 -> [(mark,negate nth,v)]
          SMark offset e -> visited (Just (SourceOffset offset)) e
          SVar v -> [(mark,0,v)]
          e -> getConst (scopedChildren (\_ x -> Const (visited mark x)) id S.empty e)
        inClause (_,guards,body)=concat [visited Nothing (case g of GBool e -> e; GPat _ e -> e) | g<-guards]++visited Nothing body
        typesOf r v mark=M.findWithDefault [] (Just "f",mark) (M.findWithDefault M.empty v (usesOf (inferenceUses r)))
        uses=[(typesOf plain v mark,nth,typesOf named v' mark) | ((mark,nth,v),(_,_,v'))<-zip (concatMap inClause (fst (tellApart (clausesOf plain)))) (concatMap inClause (clausesOf named)),v=="same"]
    check ("each use of a name in a statement has its own type: "++what++show (inferenceErrors plain++inferenceErrors named))
      (length uses>1 && all (\(types,nth,type')->take 1 (drop nth types)==type') uses && any (\(types,_,_)->types/=reverse types) uses)
  let src = unlines ["double : Int -> Int.", "double x = x + x.",
                     "typo = doubele 3.", "local totalPrice = totalPirce.",
                     "ambiguous cold cord = coed.", "wrong = double \"x\".",
                     "early = tripel 2.", "triple x = x * 3.",
                     "clauses n =", "  go apple b | apple > 5 = apple;",
                     "  go banana b = bananna + b;", "  go n 2.",
                     "extra = double 1 2 3.", "three = 3.", "called = three 4."]
      tree = either (error . errorBundlePretty) id (parse program "names.fpr" src)
      sig = sigTable tree
      st = structTable tree
  forM_ [inferTopsResult Nothing aotProf sig st tree,Sol.inferResult sig st tree] $ \result -> do
    let ds = inferenceDiagnostics result
        facts = [f | d <- ds, Just f <- [D.diagnosticFact d]]
    check ("unique visible suggestions and ambiguous refusal " ++ show facts)
      (all (`elem` facts) [D.UnknownName "doubele" (Just "double"),
         D.UnknownName "totalPirce" (Just "totalPrice"), D.UnknownName "coed" Nothing,
         D.UnknownName "tripel" (Just "triple"), D.UnknownName "bananna" (Just "banana")])
    check "argument mismatch preserves expected and actual types"
      (D.ArgumentMismatch "application of double" "Int" "String" `elem` facts &&
       any (isInfixOf "I expected `Int` for argument 1 of `double`, but it has type `String`." . D.diagnosticMessage) ds)
    -- Regression: both used to read "The types Int and Int -> t do not match."
    check ("a call with extra arguments counts them " ++ show facts)
      (D.ArgumentCount "application of double" 1 3 `elem` facts &&
       any (isInfixOf "`double` takes 1 argument, but this call gives it 3." . D.diagnosticMessage) ds)
    check "a call of a value that is not a function names its type"
      (D.NotAFunction "application of three" "Int" `elem` facts &&
       any (isInfixOf "I can't call `three`: its type is `Int`, which is not a function." . D.diagnosticMessage) ds)
  -- One spelling correction, and only when it is the only one
  -- (Diagnostic.Suggest). Regressions these catch: a guess between two
  -- equally near names, a guess for a two-letter name, and an option's typed
  -- value lost from the suggested spelling.
  check "one slip is near: a letter changed, added, dropped, or two swapped"
    (all (Suggest.near "check") ["chek","checck","chexk","chcek"] && not (Suggest.near "check" "check") && not (Suggest.near "check" "chk1"))
  check "the one near name is offered" (Suggest.closest "Sqare" ["Circle","Square"]==Just "Square")
  check "two near names give no guess" (Suggest.closest "Bao" ["Bat","Bag"]==Nothing)
  check "a name under three letters gets no guess" (Suggest.closest "ab" ["abc"]==Nothing)
  check "an option is compared whole first" (Suggest.closestOption "--no-safty" ["--no-safety","--prelude="]==Just "--no-safety")
  check "a mistyped option name keeps its value" (Suggest.closestOption "--prelud=core/p.fpr" ["--no-safety","--prelude="]==Just "--prelude=core/p.fpr")
  check "an option near nothing gets no guess" (Suggest.closestOption "--bogus" ["--no-safety","--prelude="]==Nothing)
  check "names are listed as a sentence does" (map Suggest.listed [["a"],["a","b"],["a","b","c"]]==["`a`","`a` and `b`","`a`, `b` and `c`"])
  let source="unsafe base.\nlate =\n  value = \"a\" % \"b\";\n  value.\nbad = neverBound Unit.\n"
      tops=either (error . errorBundlePretty) id (parse program "contract.fpr" source)
      sigs=sigTable tops; structs=structTable tops
      native=inferTopsResult Nothing aotProf sigs structs tops
      sol=Sol.inferResult sigs structs tops
  forM_ [native,sol] $ \result -> do
    let ds=inferenceDiagnostics result
        late=[x | x<-ds,D.diagnosticOwner x==Just "late"]
        names=[x | x<-ds,D.diagnosticCode x==D.UnboundName]
    check "delayed operator refusal owns its function" (any (isInfixOf "not defined for String" . D.diagnosticMessage) late)
    check "delayed operator refusal owns its statement point" (all ((==Just (SourceOffset (length "unsafe base.\nlate =\n  value = "))).D.diagnosticOffset) late)
    check "unbound errors have a stable semantic code" (any ((==Just "bad").D.diagnosticOwner) names)
    check "inference stores prose without marker metadata"
      (all (\x -> not ("in late:" `isInfixOf` D.diagnosticMessage x) && not ("~ " `isInfixOf` D.diagnosticMessage x)) ds)
    check "compatibility projection is explicit" (inferenceErrors result==map D.renderLegacyDiagnostic ds)
    let rendered=map (R.renderSourceDiagnostic (M.singleton "contract.fpr" source) (bindAnchors "contract.fpr" source tops)) late
    check "late diagnostic is anchored at its actual statement"
      (any (isInfixOf "contract.fpr:3:11: in late:") rendered)
  putStrLn "Structured diagnostics: producer ownership/codes, late source points, Unicode, explicit ranges, literal metadata refusal and compatibility rendering passed"
