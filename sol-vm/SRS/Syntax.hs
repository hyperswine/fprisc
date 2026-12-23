-- | Ordered first-order terms. A sequence is one node, never implicitly
-- flattened by substitution. Only observation application extends a state.
module SRS.Syntax where

import qualified Control.Exception as E
import Control.Monad (foldM, unless, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Except (ExceptT, runExceptT, throwError)
import Data.Char (isUpper, isLower)
import Data.List (intercalate)
import qualified Data.Set as S
import Data.Void (Void)
import System.Directory (canonicalizePath)
import System.FilePath ((</>), takeDirectory, takeExtension)
import System.IO (readFile')
import Text.Megaparsec hiding (State, label)
import Text.Megaparsec.Char
import qualified Text.Megaparsec.Char.Lexer as L

data Term = Var String | Node String [Term] deriving (Eq,Ord,Show)
data Formula = AP String | Truth Bool | Not Formula | Next Formula
             | And Formula Formula | Or Formula Formula | Until Formula Formula
             deriving (Eq,Ord,Show)
data Rule = Rule { rid :: Int, label :: String, site :: String, lhs :: Term, rhs :: Term }
  deriving (Eq,Show)
data Model = Model { start :: Term, equations :: [Rule], transitions :: [Rule],
                     properties :: [(String,Formula)] } deriving Show
data Clause = Import String | Init Term | Rewrite Bool Term Term String | Check Formula String
type Located = (String, Clause)

atom :: String -> Term
atom s = Node s []

sequenceTerm :: [Term] -> Term
sequenceTerm [x] = x
sequenceTerm xs = Node "$seq" xs

observeTerm :: Term -> String -> Term
observeTerm (Node "$seq" xs) name = sequenceTerm (xs ++ [atom name])
observeTerm state name = sequenceTerm [state, atom name]

render :: Term -> String
render = go False
  where
    go _ (Var v) = v
    go _ t | Just n <- number t = show n
    go _ (Node "s" [x]) = "s(" ++ go False x ++ ")"
    go _ t | Just xs <- list t = "[" ++ unwords (map (go True) xs) ++ "]"
    go _ (Node "$cons" [x,xs]) = "(" ++ go True x ++ "::" ++ go True xs ++ ")"
    go wrap (Node "$seq" xs) = let s = unwords (map (go True) xs)
                                in if wrap then "(" ++ s ++ ")" else s
    go _ (Node name _) = name
    number (Node "z" []) = Just (0 :: Int)
    number (Node "s" [t]) = (+1) <$> number t
    number _ = Nothing
    list (Node "$nil" []) = Just []
    list (Node "$cons" [x,xs]) = (x:) <$> list xs
    list _ = Nothing

type P = Parsec Void String
spaceP :: P ()
spaceP = L.space space1 (L.skipLineComment "#") empty
sym :: String -> P String
sym = L.symbol spaceP
nameChar :: P Char
nameChar = alphaNumChar <|> char '_'
ident :: P String
ident = L.lexeme spaceP ((:) <$> letterChar <*> many nameChar)
word :: String -> P String
word s = L.lexeme spaceP (try (string s <* notFollowedBy nameChar))
parens :: P a -> P a
parens = between (sym "(") (sym ")")

-- Cons binds more tightly than juxtaposition. Items containing spaces must
-- be grouped in lists. The minus atom cannot consume a transition arrow.
term :: P Term
term = sequenceTerm <$> some part

part :: P Term
part = do
  x <- unit
  let cons tailTerm = Node "$cons" [x,tailTerm]
  (sym "::" *> (cons <$> part)) <|> pure x
  where
    unit = choice
      [ parens term
      , foldr (\a b -> Node "$cons" [a,b]) (atom "$nil") <$> between (sym "[") (sym "]") (many part)
      , do n <- L.lexeme spaceP L.decimal :: P Integer
           when (n > 4096) (fail "Nat literal exceeds 4096")
           pure (iterate (\t -> Node "s" [t]) (atom "z") !! fromInteger n)
      , atom "-" <$ L.lexeme spaceP (try (char '-' <* notFollowedBy (char '-')))
      , do name <- ident
           case name of
             "s" -> Node "s" . (:[]) <$> parens term
             c:_ | isUpper c -> pure (Var name)
                 | isLower c -> pure (atom name)
             _ -> fail "expected a lowercase symbol or an uppercase variable"
      ]

formula :: P Formula
formula = implies
  where
    implies = chain disj (sym "->") (\a b -> Or (Not a) b)
    disj = chain conj (word "or") Or
    conj = chain untilP (word "and") And
    untilP = chain unary (word "until") Until
    chain sub op combine = do
      x <- sub
      (op *> (combine x <$> chain sub op combine)) <|> pure x
    unary = choice
      [ word "always" *> (Not . Until (Truth True) . Not <$> unary)
      , word "eventually" *> (Until (Truth True) <$> unary)
      , word "next" *> (Next <$> unary)
      , word "not" *> (Not <$> unary)
      , Truth True <$ word "true", Truth False <$ word "false"
      , parens implies
      , do name <- ident
           unless (any isLower (take 1 name) && name `notElem` ["and","or","until","s"])
             (fail "expected an observation name")
           pure (AP name)
      ]

clause :: P Located
clause = do
  pos <- sourcePosPretty <$> getSourcePos
  let tagged = do
        row <- sourceLine <$> getSourcePos
        _ <- sym "."
        next <- sourceLine <$> getSourcePos
        if row == next
          then option "" (try (between (sym "[") (sym "]") ident <* notFollowedBy (sym "-->" <|> sym "=")))
          else pure ""
      end = sym "."
      path = L.lexeme spaceP (char '"' *> some (noneOf "\"\n\r") <* char '"')
  item <- choice
    [ try (word "import" *> (Import <$> (path <|> ident)) <* end)
    , try (word "init" *> sym "=") *> (Init <$> term) <* end
    , try (word "check" *> (Check <$> formula <*> tagged))
    , do a <- term
         step <- (True <$ sym "-->") <|> (False <$ sym "=")
         b <- term
         Rewrite step a b <$> tagged
    ]
  pure (pos,item)

parseClauses :: FilePath -> String -> Either String [Located]
parseClauses file = either (Left . errorBundlePretty) Right . parse (spaceP *> many clause <* eof) file

-- Resolve relative to the importing file. A shared import contributes its
-- clauses once, at its first appearance. Check the active stack first.
loadModel :: FilePath -> IO (Either String Model)
loadModel file = runExceptT $ do
  root <- io (canonicalizePath file)
  (_,items) <- visit [] S.empty root
  either throwError pure (validate items)
  where
    io :: IO a -> ExceptT String IO a
    io act = liftIO (E.try act) >>= either (throwError . (show :: E.IOException -> String)) pure
    visit :: [FilePath] -> S.Set FilePath -> FilePath -> ExceptT String IO (S.Set FilePath,[Located])
    visit stack seen path
      | path `elem` stack = throwError ("import cycle: " ++ intercalate " -> " (reverse (path:stack)))
      | path `S.member` seen = pure (seen,[])
      | otherwise = do
        src <- if path == "<Nat>" then pure "X - z = X.\ns(X) - s(Y) = X - Y.\nz - s(Y) = z.\n"
                                 else io (readFile' path)
        rows <- either throwError pure (parseClauses path src)
        let expand (done,acc) (_, Import name) = do
              dest <- if name == "Nat" then pure "<Nat>" else
                io (canonicalizePath (takeDirectory path </> if null (takeExtension name) then name ++ ".srs" else name))
              (done',more) <- visit (path:stack) done dest
              pure (done',reverse more ++ acc)
            expand (done,acc) row = pure (done,row:acc)
        (done,rev) <- foldM expand (S.insert path seen,[]) rows
        pure (done,reverse rev)

validate :: [Located] -> Either String Model
validate items = do
  let variables (Var v) = S.singleton v
      variables (Node _ xs) = S.unions (map variables xs)
      named = [(pos,name) | (pos,c) <- items,
               name <- case c of Rewrite _ _ _ n -> [n]; Check _ n -> [n]; _ -> [], name /= ""]
      unique seen (pos,name)
        | name `S.member` seen = Left (pos ++ ": duplicate label " ++ name)
        | otherwise = Right (S.insert name seen)
      checkRow (pos, Rewrite _ a b _) =
        case S.toList (variables b S.\\ variables a) of
          [] -> Right ()
          vs -> Left (pos ++ ": unbound on right: " ++ unwords vs)
      checkRow (pos, Init t) | not (S.null (variables t)) = Left (pos ++ ": init must be ground")
      checkRow (pos, Import _) = Left (pos ++ ": unresolved import")
      checkRow _ = Right ()
  mapM_ checkRow items
  _ <- foldM unique S.empty named
  initial <- case [(pos,t) | (pos,Init t) <- items] of
    [] -> Left "missing init"
    [(_,t)] -> Right t
    _: (pos,_):_ -> Left (pos ++ ": multiple initial states")
  let numbered = zip [0..] items
      tag i "" = "@" ++ show i
      tag _ n = n
      rules kind = [Rule i (tag i n) pos a b | (i,(pos,Rewrite k a b n)) <- numbered, k==kind]
  pure (Model initial (rules False) (rules True) [(tag i n,f) | (i,(_,Check f n)) <- numbered])
