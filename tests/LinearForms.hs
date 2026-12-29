-- Use-site linearity (Frontend.LinearForms): `T 1 args` names the linear
-- form of T; a name may declare both forms; plain T means the only
-- declared form (D1 (b)).
import Control.Monad (unless)
import Data.List (isInfixOf)
import Frontend.LinearForms
import qualified Data.Map.Strict as M
import Diagnostic.Syntax (diagnosticMessage)
import Frontend.Linearity (buildLinInfo, checkLinearity, linearityDiagnostics)
import Frontend.Parser (program)
import Frontend.Syntax (STop (..), Ty (..))
import Text.Megaparsec (errorBundlePretty, parse)

same :: Show a => a -> a -> Bool
same a b = show a == show b

check :: String -> Bool -> IO ()
check label ok = unless ok (error label)

tops :: String -> [STop]
tops src = either (error . errorBundlePretty) id (parse program "lin.fpr" src)

-- as loadProgram for a single module: local forms, then the program pass
resolved :: String -> Either String [STop]
resolved src = do
  ts <- localForms (tops src)
  resolveForms M.empty ts ts

ok :: String -> [STop]
ok src = either (\e -> error ("unexpected: " ++ e)) id (resolved src)

linErrors :: String -> [String]
linErrors src = let ts = ok src in map diagnosticMessage $ linearityDiagnostics (checkLinearity (buildLinInfo ts) ts)

sigOf :: String -> [STop] -> ([Ty], Ty)
sigOf n ts = head ([s | TSig m s _ <- ts, m == n] ++ error ("no sig " ++ n))

both :: String
both = unlines ["Box = Type (Pb Int).", "Box = Type 1 (Lb Int)."]

main :: IO ()
main = do
  -- parsing: `T 1 args` is the type name "T 1"
  check "T 1 args parses" $
    sigOf "f" (tops "f : Map 1 Int Int -> Map Int Int.\n") `same` ([TCon "Map 1" [TCon "Int" [], TCon "Int" []]], TCon "Map" [TCon "Int" [], TCon "Int" []])
  check "qualified M.T 1 parses" $
    fst (sigOf "f" (tops "f : M.Map 1 k -> Int.\n")) `same` [TCon "M.Map 1" [TVarT "k"]]
  check "T 1 nests in parens" $
    fst (sigOf "f" (tops "f : List (Box 1) -> Int.\n")) `same` [TCon "List" [TCon "Box 1" []]]
  check "a numeric argument is not a type: T 12 stays a parse error" $
    either (const True) (const False) (parse program "x.fpr" "f : Map 12 Int -> Int.\n")

  -- where the declaration's mark stands (decision 4 of the declaration formers
  -- page, built 25 Dec 2026): after the former. Catches a parser that takes the
  -- old place again, that reads a number other than 1 as "not linear" (as it
  -- did until then), or whose refusal stops naming the rewrite.
  let declared src = [(n, l, ps) | TType n l ps _ <- tops src]
      refusal src = either errorBundlePretty (const "accepted") (parse program "decl.fpr" src)
      says part src = part `isInfixOf` refusal src
  check "the mark follows Type, with constructors" $
    declared "Tok = Type 1 (Tk Int | Nil).\n" == [("Tok", True, [])]
  check "the mark follows Type, with a parameter and a newtype" $
    declared "Vector a = Type 1 Int.\n" == [("Vector", True, ["a"])]
  check "no mark is an ordinary type" $
    declared "Vector a = Type Int.\n" == [("Vector", False, ["a"])]
  check "the old place is refused, and the refusal prints the rewrite" $
    says "write `Tok = Type 1 ...` (the `Tok 1 = Type ...` form was removed before 1.0)" "Tok 1 = Type (Tk Int).\n"
  check "the rewrite keeps the parameters in their order" $
    says "write `Map k v = Type 1 ...` (the `Map 1 k v = Type ...` form" "Map 1 k v = Type Int.\n"
  check "a multiplicity other than 1 is refused after Type" $
    says "the only multiplicity is 1 (linear)" "Tok = Type 2 (Tk Int).\n"
  check "and in the old place" $
    says "the only multiplicity is 1 (linear)" "Tok 2 = Type (Tk Int).\n"
  check "zero is not a way to say ordinary" $
    says "the only multiplicity is 1 (linear)" "Tok = Type 0 (Tk Int).\n"
  check "a linear CoType is refused in the new place" $
    says "linear CoType `Stream` is not supported" "Stream a = CoType 1 (Cons a (Stream a)).\n"
  check "and in the old place" $
    says "linear CoType `Stream` is not supported" "Stream 1 a = CoType (Cons a (Stream a)).\n"
  check "the alias of a linear form keeps its spelling" $
    [(a, b) | TAlias a b <- tops "Map 1 = MapLin.\n"] == [("Map 1", "MapLin")]

  -- both forms under one name: two distinct types
  let bt = ok (both ++ "f : Box 1 -> Box.\nf b = 0.\n")
  check "both forms are declared" $ [(n, l) | TType n l _ _ <- bt] == [("Box", False), ("Box 1", True)]
  check "plain T is the persistent form, T 1 the linear one" $
    sigOf "f" bt `same` ([TCon "Box 1" []], TCon "Box" [])
  check "the persistent form may be duplicated" $
    null (linErrors (both ++ "d : Box -> (Box, Box).\nd b = (b, b).\n"))
  check "the linear form may not" $
    any ("used 2 time" `isInfixOf`) (linErrors (both ++ "d : Box 1 -> (Box 1, Box 1).\nd b = (b, b).\n"))

  -- one form only: plain T means it; T 1 is the same type when it is linear
  let lt = ok "Tok = Type 1 (Tk Int).\nf : Tok 1 -> Tok.\nf t = t.\n"
  check "a linear-only name keeps its name" $ [(n, l) | TType n l _ _ <- lt] == [("Tok", True)]
  check "T 1 on a linear-only name is T" $ sigOf "f" lt `same` ([TCon "Tok" []], TCon "Tok" [])
  check "plain T on a linear-only name is still linear" $
    any ("used 2 time" `isInfixOf`) (linErrors "Tok = Type 1 (Tk Int).\nd : Tok -> (Tok, Tok).\nd t = (t, t).\n")
  check "the prelude's Vector: Vector 1 a is Vector a" $
    case resolveForms M.empty (tops "Vector a = Type 1 Int.\n") (tops "f : Vector 1 Int -> Int.\n") of
      Right ts -> sigOf "f" ts `same` ([TCon "Vector" [TCon "Int" []]], TCon "Int" [])
      Left e -> error e
  let vlin = M.fromList [("Vector 1", "VectorLin")]
      vctx = tops "VectorLin a = Type 1 Int.\n"
  check "an aliased linear form: Vector 1 a is the alias target" $
    case resolveForms vlin vctx (tops "f : Vector 1 Int -> Int.\n") of
      Right ts -> sigOf "f" ts `same` ([TCon "VectorLin" [TCon "Int" []]], TCon "Int" [])
      Left e -> error e
  check "plain T is the alias too while T has no persistent form" $
    case resolveForms vlin vctx (tops "f : Vector Int -> Int.\n") of
      Right ts -> sigOf "f" ts `same` ([TCon "VectorLin" [TCon "Int" []]], TCon "Int" [])
      Left e -> error e
  check "plain T stays the persistent form once one is declared" $
    case resolveForms vlin (vctx ++ tops "Vector a = Type (Pv Int).\n") (tops "f : Vector Int -> Vector 1 Int.\n") of
      Right ts -> sigOf "f" ts `same` ([TCon "Vector" [TCon "Int" []]], TCon "VectorLin" [TCon "Int" []])
      Left e -> error e

  -- T 1 where T has no linear form
  let refused src = either (\e -> "asks for the linear form" `isInfixOf` e) (const False) (resolved src)
  check "a local persistent type names both repairs" $
    case resolved "Packet = Type (Mk Int).\nf : Packet 1 -> Int.\n" of
      Left why -> why == "`Packet 1` asks for the linear form of `Packet`. I can't find that form. Use `Packet` here, or declare a linear form with `Type 1`."
      Right _ -> False
  check "T 1 on a persistent-only type is refused" $ refused "P = Type (Mk Int).\nf : P 1 -> Int.\nf p = 0.\n"
  check "T 1 on a builtin type is refused" $ refused "f : Int 1 -> Int.\nf p = 0.\n"
  check "T 1 inside a constructor field is resolved too" $ refused "P = Type (Mk Int).\nQ = Type (Mq (P 1)).\n"

  -- qualified names after module qualification ("T 1@hash")
  check "unmarkLinear sees the mark before the hash" $
    unmarkLinear "Map 1@abc" == Just "Map@abc" && unmarkLinear "Map@abc" == Nothing && unmarkLinear "M.Map 1" == Just "M.Map"
  let unit = [TType "Box@h" False [] [("Pb@h", [])], TType "Box 1@h" True [] [("Lb@h", [])], TType "Tok@h" True [] [("Tk@h", [])]]
      use = [TSig "f" ([TCon "Box 1@h" []], TCon "Tok 1@h" []) [Nothing]]
  check "a unit's both-form and linear-only names resolve after qualification" $
    case resolveForms M.empty (unit ++ use) use of
      Right ts -> sigOf "f" ts `same` ([TCon "Box 1@h" []], TCon "Tok@h" [])
      Left e -> error e
  -- the linear form as an alias of a builtin (std/map: `Map 1 = MapLin.`)
  let am = either error id (localForms (tops "Map k v = Type (Mk k v).\nMap 1 = MapLin.\nf : Map 1 k v -> Map k v.\n"))
  check "an alias declares the linear form: plain T stays persistent, T 1 stays for the alias" $
    sigOf "f" am `same` ([TCon "Map 1" [TVarT "k", TVarT "v"]], TCon "Map" [TVarT "k", TVarT "v"])
  check "another module's aliased linear form resolves to the alias target" $
    case resolveForms (M.fromList [("Map 1@h", "MapLin")]) [TType "Map@h" False ["k", "v"] [("Mk@h", [])]]
           [TSig "g" ([TCon "Map 1@h" [TVarT "k", TVarT "v"]], TCon "Map@h" [TVarT "k", TVarT "v"]) [Nothing]] of
      Right ts -> sigOf "g" ts `same` ([TCon "MapLin" [TVarT "k", TVarT "v"]], TCon "Map@h" [TVarT "k", TVarT "v"])
      Left e -> error e
  putStrLn "LinearForms: ok"
