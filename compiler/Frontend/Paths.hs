{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Intent: Typed path/schema expansion as a source-to-source transformation:
-- `expandPathLits` replaces each `@Model.hp`, `@Msg`, `@Msg.codec`,
-- `@Query.mailbox` and `@f.cost` by ordinary code made from the declaration
-- that it names (a lens, a wire codec, a codec with its type described, a
-- mailbox witness, the function's cost as text), and says why where it cannot.
-- It runs before inference, which checks that code like any other. The names in it may be a module's, `T.Model` in Sol and
-- `Model@HASH` natively; `bareName` gives the name as the declaration writes it.
module Frontend.Paths
  ( shapeTyTable,
    typeTyTable,
    expandPathLits,
    bareName,
    Costs (..),
    CostText (..),
    notAnalysed,
    costPath,
    costsAsked,
  )
where

import Precond (codecPredicate, refinedRange, refinedTable)
import Blake3 ( moduleHashHex )
import Core.Syntax ( Name, isTypeName )
import Data.List ( intercalate, nub )
import Frontend.Parser ( utf8Bytes )
import Frontend.Syntax
    ( Ty(..),
      STop(TStruct, TShape, TType, TBind, TEval),
      SGuard(GPat, GBool),
      SPat(PWild, PStr, PCon, PTup, PVar),
      SStmt(SBindPat, SBind, SUnit),
      Seg(SegExpr, SegStr),
      SHandlerArm(..),
      SExpr(SStrI, SInt, SVar, SMark, SApp, SLam, SBlock, SCase, SBin,
            SUnary, SProj, STup, SList, SRec, SUpd, SWith, SPerform, SHandle, SExit, SStage,
            SDelay, SForce),
      mapGuardE )
import Data.Maybe ( isJust )
import qualified Data.Map.Strict as M
    ( (!), lookup, member, notMember, fromList, Map )
import qualified Data.Set as S

shapeTyTable :: [STop] -> M.Map Name [(Name, Ty)]
shapeTyTable tops = M.fromList [(n, fs) | TShape n fs <- tops]

-- the declared SUM types, for codec literals (`@Msg`): name -> constructors
type WireTypes = (M.Map Name [(Name, [Ty])], M.Map Name (Name, Ty, SExpr))

typeTyTable :: [STop] -> WireTypes
typeTyTable tops = (M.fromList [(n, cs) | TType n _ _ cs <- tops], refinedTable tops)

expandPathLits :: Costs -> M.Map Name [(Name, Ty)] -> WireTypes -> [STop] -> ([String], [STop])
expandPathLits costs tbl (ttbl, refs) tops =
  let env = PathEnv tbl ttbl refs costs
   in (nub (concatMap (errsTop env) tops), map (expandTop env) tops)

data PathEnv = PathEnv
  { peShapes :: M.Map Name [(Name, Ty)],
    peTypes :: M.Map Name [(Name, [Ty])],
    peRefs :: M.Map Name (Name, Ty, SExpr),
    peCosts :: Costs
  }

expandTop :: PathEnv -> STop -> STop
expandTop env (TBind n ps gs b) = TBind n ps (map (mapGuardE (expandExpr env)) gs) (expandExpr env b)
expandTop env (TStruct n as fs) = TStruct n as [(f, expandExpr env e) | (f, e) <- fs]
-- a script statement (`> ...`, Sol) holds expressions like any binding
expandTop env (TEval e) = TEval (expandExpr env e)
expandTop _ t = t

-- every expression a declaration holds, itself and its parts
expressions :: STop -> [SExpr]
expressions = concatMap parts . \case
  TBind _ _ gs b -> [case g of GBool e -> e; GPat _ e -> e | g <- gs] ++ [b]
  TStruct _ _ fs -> map snd fs
  TEval e -> [e]
  _ -> []
  where parts e = e : concatMap parts (exprChildren e)

errsTop :: PathEnv -> STop -> [String]
errsTop env (TBind _ _ gs b) = concatMap errsG gs ++ errsExpr env b
  where
    errsG (GBool e) = errsExpr env e
    errsG (GPat _ e) = errsExpr env e
errsTop env (TStruct _ _ fs) = concatMap (errsExpr env . snd) fs
errsTop env (TEval e) = errsExpr env e
errsTop _ _ = []

splitDots :: String -> [String]
splitDots s = case break (== '.') s of
  (a, []) -> [a]
  (a, _ : r) -> a : splitDots r

-- The literal's root is the longest dotted prefix that names a declared
-- shape: a shape from a `use`d module is declared under its qualified
-- name (`T.Model`), and the module's own `@Model.hp` is qualified to
-- match (Modules.reSelf), so the root is not always the first segment.
-- The root's last segment is a type name (upper case); sol file-path
-- literals (lower-case or '/' roots) never match and pass through.
pathTarget :: PathEnv -> SExpr -> Maybe (String, Name, [Name], [(Name, Ty)])
pathTarget env e = case e of
  SApp (SVar "Path") (SStrI [SegStr p])
    | segs <- splitDots p,
      (root, fields, fs) : _ <-
        [ (root, drop k segs, fs)
        | k <- reverse [1 .. length segs],
          let root = intercalate "." (take k segs),
          isTypeName (last (take k segs)),
          Just fs <- [M.lookup root (peShapes env)]
        ] ->
        Just (p, root, fields, fs)
  _ -> Nothing

-- `@Msg` where Msg is a declared SUM type: its wire codec (codecFor);
-- qualified (`T.Msg`) when the type comes from a `use`d module
codecTarget :: PathEnv -> SExpr -> Maybe (Name, [(Name, [Ty])])
codecTarget env e = case e of
  SApp (SVar "Path") (SStrI [SegStr p@(_ : _)])
    | isTypeName (last (splitDots p)),
      M.notMember p (peShapes env),
      Just cs <- M.lookup p (peTypes env) -> Just (p, cs)
    | Just _ <- M.lookup p (peRefs env) -> Just (p, [])
  _ -> Nothing

expandExpr :: PathEnv -> SExpr -> SExpr
expandExpr env e
  | Just (p, t) <- describedTarget env e = either (const e) id (describedFor env p t)
  | Just (p, root, fields, fs) <- pathTarget env e =
      case rewriteLit env p root fields fs of
        Right e' -> e'
        Left _ -> e -- reported via errsExpr; keep the tree well-formed
  | Just (p, cs) <- codecTarget env e = either (const e) id (codecFor env p cs)
  | Just (p, cs) <- mailboxTarget env e = either (const e) id (mailboxFor env p cs)
  | Just t <- costTarget env e = either (const e) id (costFor env t)
expandExpr env e = descendExpr env e

errsExpr :: PathEnv -> SExpr -> [String]
errsExpr env e
  | Just (p, t) <- describedTarget env e = either (: []) (const []) (describedFor env p t)
  | Just (p, root, fields, fs) <- pathTarget env e =
      either (: []) (const []) (rewriteLit env p root fields fs)
  | Just (p, cs) <- codecTarget env e = either (: []) (const []) (codecFor env p cs)
  | Just (p, cs) <- mailboxTarget env e = either (: []) (const []) (mailboxFor env p cs)
  | Just t <- costTarget env e = either (: []) (const []) (costFor env t)
errsExpr env e = concatMap (errsExpr env) (exprChildren e)

-- THE CODEC.  A bare literal `@Msg` over a declared sum type is
--
--   { enc : Msg -> Wire, dec : Wire -> Result Msg String }
--
-- minted from the declaration, as a path is from a record's.  It is what
-- lets a message cross a wire (a page, a log) as TEXT and still be a checked
-- value of its type on the other side: an unknown constructor, a wrong
-- number of fields or a field of the wrong kind is an Err that says so,
-- never a value of the wrong shape.  Fields may be anything `wireable`
-- accepts.  Ordinary code downstream: no new type-system machinery.
codecFor :: PathEnv -> Name -> [(Name, [Ty])] -> Either String SExpr
codecFor env p _ = case wireable env [] (TCon p []) of
  Left why -> Left ("codec literal @" ++ bareName p ++ ": " ++ why)
  Right () -> Right (SRec [("enc", encExpr env (TCon p [])), ("dec", decExpr env (TCon p []))])

-- `@T.codec`: T is Int, String, Bool, a declared type, or a record's field
-- (`@Answers.names.codec`, the way to name a List or a tuple). A record that has
-- a field called `codec` keeps the ordinary path to it.
describedTarget :: PathEnv -> SExpr -> Maybe (String, Ty)
describedTarget env e = case e of
  SApp (SVar "Path") (SStrI [SegStr p])
    | (field, '.' : rest) <- break (== '.') (reverse p),
      field == reverse "codec",
      not (isField p),
      root <- reverse rest,
      Just t <- named root -> Just (root, t)
  _ -> Nothing
  where
    literal p = SApp (SVar "Path") (SStrI [SegStr p])
    isField p = case pathTarget env (literal p) of
      Just (_, root, fields@(_ : _), fs) -> either (const False) (const True) (validatePath env p root fields fs)
      _ -> False
    named root
      | root `elem` ["Int", "String", "Bool"] = Just (TCon root [])
      | M.member root (peShapes env) || M.member root (peTypes env) || M.member root (peRefs env) = Just (TCon root [])
      | Just (_, shape, fields@(_ : _), _) <- pathTarget env (literal root) = fieldTy env shape fields
      | otherwise = Nothing

-- THE COST of a top-level function f, `@f.cost` or `@M.f.cost`:
--
--   { function : String, work : String, alloc : String, status : String, assumes : String }
--
-- the bounds `--cost` derives, as text a program can publish (std/api `costs`).
-- They are known only once the program is checked and lowered, so the compiler
-- does that twice (Compile.compileWithReport): first with every cost saying
-- "not analysed", then with what it found, which must come out the same.
-- Sol derives no costs and keeps "not analysed", as `fpr check` does.
data Costs = Costs
  { costsOf :: Name -> Maybe CostText, -- ^ Nothing: the program has no such function
    costsOrFile :: Bool -- ^ a lower-case path may be a file's name (Sol)
  }

data CostText = CostText {costWork, costAlloc, costStatus, costAssumes :: String}
  deriving (Eq, Show)

notAnalysed :: CostText
notAnalysed = CostText "" "" "not analysed" ""

-- | The function that a `@f.cost` literal's text names, and what follows it:
-- `@M.f.cost.work` is the one field.
costPath :: String -> Maybe (Name, [Name])
costPath p = case span isTypeName (splitDots p) of
  (modules, f : "cost" : fields) | not (null f) -> Just (intercalate "." (modules ++ [f]), fields)
  _ -> Nothing

-- | The functions whose cost a program asks for, as it names them.
costsAsked :: [STop] -> S.Set Name
costsAsked tops = S.fromList [f | t <- tops, SApp (SVar "Path") (SStrI [SegStr p]) <- expressions t, Just (f, _) <- [costPath p]]

-- A name that is no function's may be a file's, or start with a record's type
-- whose own field is called `cost`: those stay the paths they are.
costTarget :: PathEnv -> SExpr -> Maybe (Name, [Name])
costTarget env e = case e of
  SApp (SVar "Path") (SStrI [SegStr p])
    | Just (f, fields) <- costPath p,
      if costsOrFile (peCosts env) then known f && all (`elem` map fst (costFields f notAnalysed)) fields
        else known f || '.' `notElem` f -> Just (f, fields)
  _ -> Nothing
  where known = isJust . costsOf (peCosts env)

costFields :: Name -> CostText -> [(Name, String)]
costFields f c = [("function", bareName f), ("work", costWork c), ("alloc", costAlloc c), ("status", costStatus c), ("assumes", costAssumes c)]

costFor :: PathEnv -> (Name, [Name]) -> Either String SExpr
costFor env (f, fields) = case (costsOf (peCosts env) f, fields) of
  (Nothing, _) -> bad ("this program has no top-level function " ++ f)
  (Just c, []) -> Right (SRec [(k, text v) | (k, v) <- costFields f c])
  (Just c, [k]) | Just v <- lookup k (costFields f c) -> Right (text v)
  (Just c, _) -> bad ("the fields of a cost are " ++ intercalate ", " (map fst (costFields f c)))
  where
    bad why = Left ("cost literal @" ++ intercalate "." (f : "cost" : fields) ++ ": " ++ why)
    text = strLit . utf8Bytes -- a bound is written with a "·"

-- THE DESCRIBED CODEC:
--
--   { enc : T -> Wire, dec : Wire -> Result T String, type : Wire }
--
-- `type` is what T is, as a value (typeWire), so what publishes T to others
-- (std/api) reads it from the declaration and cannot say something else.
-- A literal of its own: a program that only sends `@Msg` carries no description.
describedFor :: PathEnv -> String -> Ty -> Either String SExpr
describedFor env p t = case wireable env [] t >> typeWire env t of
  Left why -> Left ("codec literal @" ++ bareName p ++ ".codec: " ++ why)
  Right described -> Right (SRec [("enc", encExpr env t), ("dec", decExpr env t), ("type", described)])

-- A wireable type as a `Wire` value. A declared type carries its name, so a
-- reader can tell two uses of one type from two types alike:
--
--   ["Int"]  ["String"]  ["Bool"]  ["List", t]  ["Tuple", t, ...]
--   ["Record", name, {field: t}]
--   ["Sum", name, [constructor, t, ...], ...]
--   ["Refined", name, base, variable, predicate, {"min": n, "max": n}]
--
-- min and max are of the value, or of the length of a List or String (in
-- bytes); the predicate is the whole rule, written one way for each predicate.
typeWire :: PathEnv -> Ty -> Either String SExpr
typeWire env t = case t of
  TCon n [] | n `elem` ["Int", "String", "Bool"] -> Right (con n [])
  TCon "List" [a] -> con "List" . (: []) <$> typeWire env a
  TTup ts -> con "Tuple" <$> mapM (typeWire env) ts
  TCon n []
    | Just (v, base, predicate) <- M.lookup n (peRefs env) -> do
        b <- typeWire env base
        text <- maybe (Left ("the predicate of " ++ bareName n ++ " is not made of comparisons, `and`, `or`, `+`, `-`, `*`, `len` and literals, so it cannot be described")) Right (predText predicate)
        let (lo, hi) = refinedRange v base predicate
            ends = [STup [strLit k, SApp (SVar "WInt") (SInt x)] | (k, Just x) <- [("min", lo), ("max", hi)]]
        Right (con "Refined" [text' n, b, SApp (SVar "WStr") (strLit v), SApp (SVar "WStr") (strLit text), SApp (SVar "WRec") (SList ends)])
    | Just fs <- M.lookup n (peShapes env) -> do
        ts <- mapM (\(f, ft) -> (\x -> STup [strLit f, x]) <$> typeWire env ft) fs
        Right (con "Record" [text' n, SApp (SVar "WRec") (SList ts)])
    | Just cs <- M.lookup n (peTypes env) -> do
        cons <- mapM (\(c, tys) -> con (bareName c) <$> mapM (typeWire env) tys) cs
        Right (con "Sum" (text' n : cons))
  _ -> Left "a field's type cannot be described"
  where
    con c as = appVar "WCon" [strLit c, SList as]
    text' n = SApp (SVar "WStr") (strLit (bareName n))

-- a predicate as source text, bracketed only where it must be; Nothing for
-- anything outside the forms a refined alias may use (Precond.validatePre)
predText :: SExpr -> Maybe String
predText = go (0 :: Int)
  where
    go outer e = case e of
      SMark _ a -> go outer a
      SVar v -> Just v
      SInt n -> Just (if n < 0 then "(" ++ show n ++ ")" else show n)
      SUnary "-" a -> (\x -> "(-" ++ x ++ ")") <$> go 6 a
      SApp (SVar "len") a -> ("len " ++) <$> go 9 a
      SApp (SApp (SVar c) a) b | Just op <- lookup c [("and2", "and"), ("or2", "or")] -> go outer (SBin op a b)
      SBin op a b | Just (prec, l, r) <- lookup op table -> do
        x <- go l a
        y <- go r b
        Just (if prec < outer then "(" ++ x ++ " " ++ op ++ " " ++ y ++ ")" else x ++ " " ++ op ++ " " ++ y)
      _ -> Nothing
    table =
      [("or", (1, 1, 2)), ("and", (2, 2, 3))]
        ++ [(op, (4, 5, 5)) | op <- ["==", "!=", "<", "<=", ">", ">="]]
        ++ [("+", (5, 5, 6)), ("-", (5, 5, 6)), ("*", (6, 6, 7))]

-- `@Query.mailbox` where Query is a declared sum type
mailboxTarget :: PathEnv -> SExpr -> Maybe (Name, [(Name, [Ty])])
mailboxTarget env e = case e of
  SApp (SVar "Path") (SStrI [SegStr p])
    | (field, '.' : rest) <- break (== '.') (reverse p),
      field == reverse "mailbox",
      root <- reverse rest,
      Just cs <- M.lookup root (peTypes env) -> Just (root, cs)
  _ -> Nothing

-- THE WITNESS of a message type, a `Mailbox Query` (std/typedactor register and
-- check; docs/2026-12-13-TYPED-ACTORS-T4.md):
--
--   mailboxAs "<hash> Query" (fn u -> case u of (f1, f2) -> Put f1 f2)
--
-- The function is never called: that it answers a Query is what types the
-- witness. The hash is of the declaration (typeText), so two programs that
-- declare the same Query agree, wherever the declaration is.
mailboxFor :: PathEnv -> Name -> [(Name, [Ty])] -> Either String SExpr
mailboxFor env p cs
  | any (any variable . snd) cs = Left ("mailbox literal @" ++ shown ++ ".mailbox: " ++ shown ++ " has type parameters: declare the message type without them")
  | (c, tys) : _ <- cs =
      let vs = ["f" ++ show i | i <- [1 .. length tys]]
          made = foldl SApp (SVar c) (map SVar vs)
          body = case vs of
            [] -> made
            [v] -> SLam [v] made
            _ -> SLam ["u"] (SCase (SVar "u") [(PTup (map PVar vs), made)])
       in Right (appVar "mailboxAs" [strLit (moduleHashHex (typeText env p) ++ " " ++ shown), if null vs then SLam ["_"] body else body])
  | otherwise = Left ("mailbox literal @" ++ shown ++ ".mailbox: " ++ shown ++ " has no constructors")
  where
    shown = bareName p
    variable t = case t of
      TVarT _ -> True
      TVApp _ _ -> True
      TCon _ ts -> any variable ts
      TTup ts -> any variable ts
      TArrT a b -> variable a || variable b
      TRecT fs r -> any (variable . snd) fs || r /= Nothing
      TOther -> False

-- A declared type as one text: its name, constructors and fields, and the
-- declared types those name, each written out where it is first met and by its
-- number after that (a type may hold itself).
typeText :: PathEnv -> Name -> String
typeText env root = fst (ty (TCon root []) [])
  where
    ty t seen = case t of
      TCon n args ->
        let (as, seen1) = list args seen
            (name, seen2) = named n seen1
         in ("(" ++ name ++ as ++ ")", seen2)
      TVarT v -> ("'" ++ v, seen)
      TVApp v args -> let (as, s) = list args seen in ("('" ++ v ++ as ++ ")", s)
      TTup ts -> let (as, s) = list ts seen in ("(," ++ as ++ ")", s)
      TArrT a b -> let (as, s) = list [a, b] seen in ("(->" ++ as ++ ")", s)
      TRecT fs r -> let (as, s) = fields fs seen in ("{" ++ as ++ maybe "" ('|' :) r ++ "}", s)
      TOther -> ("_", seen)
    list ts seen = foldl (\(out, s) t -> let (x, s') = ty t s in (out ++ " " ++ x, s')) ("", seen) ts
    fields fs seen = foldl (\(out, s) (f, t) -> let (x, s') = ty t s in (out ++ " " ++ f ++ ":" ++ x, s')) ("", seen) fs
    named n seen
      | Just i <- lookup n (zip (reverse seen) [0 :: Int ..]) = ("#" ++ show i, seen)
      | Just fs <- M.lookup n (peShapes env) = let (out, s) = fields fs (n : seen) in (bareName n ++ "{" ++ out ++ "}", s)
      | Just cs <- M.lookup n (peTypes env) =
          let (out, s) = foldl (\(o, s0) (c, ts) -> let (x, s1) = list ts s0 in (o ++ "|" ++ bareName c ++ x, s1)) ("", n : seen) cs
           in (bareName n ++ "=" ++ out, s)
      | otherwise = (bareName n, seen)

rewriteLit :: PathEnv -> String -> Name -> [Name] -> [(Name, Ty)] -> Either String SExpr
rewriteLit env p root [] _ = schemaFor env p root
rewriteLit env p root fields fs = do
  validatePath env p root fields fs
  -- a field whose type can go on the wire also carries its codec, so a
  -- durable field needs nothing but its path (std/live.fpr `field`), and
  -- the ZERO of its type, a value to build a message around when the
  -- page supplies the field (std/view.fpr `sendWith codec Cash @Client.tender`)
  let codec = case fieldTy env root fields of
        Just t | Right () <- wireable env [] t ->
          [("enc", encExpr env t), ("dec", decExpr env t), ("zero", zeroExpr env t)]
        _ -> []
  pure $
    SRec
      ( [ ("get", SLam ["s"] (SProj (SVar "s") fields)),
          ("set", SLam ["v", "s"] (SUpd (SVar "s") [(fields, SVar "v")])),
          ("segs", SList [SStrI [SegStr f] | f <- fields])
        ]
          ++ codec
      )

fieldTy :: PathEnv -> Name -> [Name] -> Maybe Ty
fieldTy env shape (f : rest) = case lookup f =<< M.lookup shape (peShapes env) of
  Just t | null rest -> Just t
  Just (TCon sub []) -> fieldTy env sub rest
  _ -> Nothing
fieldTy _ _ [] = Nothing

-- ---- the wire: encoders and decoders BY TYPE STRUCTURE ---------------------
-- Int, String, Bool, List t, tuples, declared records and declared sum types
-- (recursively) go through the prelude's neutral `Wire` tree.  The code is
-- generated inline at the literal, from prelude names only, so it is
-- ordinary code in whichever unit holds the literal.  A RECURSIVE type is
-- refused: inlining it would not end.
wireable :: PathEnv -> [Name] -> Ty -> Either String ()
wireable env seen t = case t of
  TCon "Int" [] -> Right ()
  TCon "String" [] -> Right ()
  TCon "Bool" [] -> Right ()
  TCon "List" [a] -> wireable env seen a
  TTup ts -> mapM_ (wireable env seen) ts
  TCon n []
    | n `elem` seen -> Left ("type " ++ n ++ " is recursive: it cannot go on the wire yet")
    | Just (_, base, _) <- M.lookup n (peRefs env) -> wireable env (n : seen) base
    | Just fs <- M.lookup n (peShapes env) -> mapM_ (wireable env (n : seen) . snd) fs
    | Just cs <- M.lookup n (peTypes env) -> mapM_ (mapM_ (wireable env (n : seen)) . snd) cs
  _ -> Left "a field's type is not Int, String, Bool, a List or tuple of those, or a declared record or sum type"

bareName :: Name -> Name
bareName c = reverse (takeWhile (/= '.') (reverse (takeWhile (/= '@') c)))

strLit :: String -> SExpr
strLit x = SStrI [SegStr x]

appVar :: Name -> [SExpr] -> SExpr
appVar f = foldl SApp (SVar f)

encExpr :: PathEnv -> Ty -> SExpr
encExpr env t = case t of
  TCon "Int" [] -> SVar "WInt"
  TCon "String" [] -> SVar "WStr"
  TCon "Bool" [] -> SVar "WBool"
  TCon "List" [a] -> SLam ["xs"] (SApp (SVar "WList") (appVar "wireMap" [encExpr env a, SVar "xs"]))
  TTup ts ->
    let vs = ["t" ++ show i | i <- [1 .. length ts]]
     in SLam ["p"] (SCase (SVar "p") [(PTup (map PVar vs), SApp (SVar "WList") (SList [SApp (encExpr env ti) (SVar v) | (ti, v) <- zip ts vs]))])
  TCon n []
    | Just (_, base, _) <- M.lookup n (peRefs env) -> encExpr env base
    | Just fs <- M.lookup n (peShapes env) ->
        SLam ["r"] (SApp (SVar "WRec") (SList [STup [strLit f, SApp (encExpr env ft) (SProj (SVar "r") [f])] | (f, ft) <- fs]))
    | Just cs <- M.lookup n (peTypes env) ->
        SLam ["m"] (SCase (SVar "m")
          [ (PCon c [PVar ("f" ++ show i) | (i, _) <- zip [1 :: Int ..] tys],
             appVar "WCon" [strLit (bareName c), SList [SApp (encExpr env ti) (SVar ("f" ++ show i)) | (i, ti) <- zip [1 :: Int ..] tys]])
          | (c, tys) <- cs ])
  _ -> SVar "WStr"

-- decoders answer Result a String; `wireAnd` is bind, `wireAt` names the place
decExpr :: PathEnv -> Ty -> SExpr
decExpr env t = case t of
  TCon "Int" [] -> SVar "wireToInt"
  TCon "String" [] -> SVar "wireToStr"
  TCon "Bool" [] -> SVar "wireToBool"
  TCon "List" [a] -> SApp (SVar "wireToList") (decExpr env a)
  TTup ts ->
    let n = length ts
        ws = ["w" ++ show i | i <- [1 .. n]]
        vs = ["v" ++ show i | i <- [1 .. n]]
        done = SApp (SVar "Ok") (STup (map SVar vs))
        step (ti, w, v) rest = appVar "wireAnd" [SApp (decExpr env ti) (SVar w), SLam [v] rest]
     in SLam ["w"] (SCase (SVar "w")
          [ (PCon "WList" [foldr (\x acc -> PCon "Cons" [PVar x, acc]) (PCon "Nil" []) ws], foldr step done (zip3 ts ws vs)),
            (PWild, SApp (SVar "Err") (strLit ("expected a " ++ show n ++ "-tuple"))) ])
  TCon n []
    | Just (v, base, predicate) <- M.lookup n (peRefs env) ->
        let accepted = SApp (SVar "Ok") (SVar v)
            refused = SApp (SVar "Err") (strLit (bareName n ++ maybe ": refinement failed" (" needs " ++) (predText predicate)))
            check = SCase (codecPredicate v base predicate)
                      [(PCon "True" [], accepted), (PCon "False" [], refused)]
         in SLam ["$wire"] (appVar "wireAnd" [SApp (decExpr env base) (SVar "$wire"), SLam [v] check])
    | Just fs <- M.lookup n (peShapes env) ->
        let vs = ["v" ++ show i | i <- [1 .. length fs]]
            done = SApp (SVar "Ok") (SRec [(f, SVar v) | ((f, _), v) <- zip fs vs])
            step ((f, ft), v) rest =
              appVar "wireAnd" [appVar "wireAt" [strLit f, appVar "wireAnd" [appVar "wireField" [strLit f, SVar "fs"], decExpr env ft]], SLam [v] rest]
         in SLam ["w"] (SCase (SVar "w")
              [ (PCon "WRec" [PVar "fs"], foldr step done (zip fs vs)),
                (PWild, SApp (SVar "Err") (strLit ("expected a " ++ bareName n ++ " record"))) ])
    | Just cs <- M.lookup n (peTypes env) ->
        let con (c, tys) =
              let k = length tys
                  ws = ["w" ++ show i | i <- [1 .. k]]
                  vs = ["v" ++ show i | i <- [1 .. k]]
                  done = SApp (SVar "Ok") (foldl SApp (SVar c) (map SVar vs))
                  step (i, ti, w, v) rest = appVar "wireAnd" [appVar "wireAt" [strLit (bareName c ++ " field " ++ show i), SApp (decExpr env ti) (SVar w)], SLam [v] rest]
               in ( PStr (bareName c),
                    SCase (SVar "as")
                      [ (foldr (\x acc -> PCon "Cons" [PVar x, acc]) (PCon "Nil" []) ws, foldr step done (zip4' [1 :: Int ..] tys ws vs)),
                        (PWild, SApp (SVar "Err") (strLit (bareName c ++ ": expected " ++ show k ++ " field(s)"))) ] )
         in SLam ["w"] (appVar "wireAnd" [SApp (SVar "wireCon") (SVar "w"),
              SLam ["na"] (SCase (SVar "na")
                [ (PTup [PVar "n", PVar "as"],
                   SCase (SVar "n") (map con cs ++ [(PWild, SApp (SVar "Err") (SStrI [SegStr (bareName n ++ ": no such message: "), SegExpr (SVar "n")]))])) ])])
  _ -> SVar "wireToStr"
  where
    zip4' (a : as) (b : bs) (c : cs) (d : ds) = (a, b, c, d) : zip4' as bs cs ds
    zip4' _ _ _ _ = []

-- the zero of a wireable type: 0, "", False, Nil, tuples and records of
-- zeros, a sum type's FIRST constructor over zeros.  `wireable` has
-- refused recursive types, so this ends.
zeroExpr :: PathEnv -> Ty -> SExpr
zeroExpr env t = case t of
  TCon "Int" [] -> SInt 0
  TCon "String" [] -> strLit ""
  TCon "Bool" [] -> SVar "False"
  TCon "List" [_] -> SList []
  TTup ts -> STup (map (zeroExpr env) ts)
  TCon n []
    | Just (_, base, _) <- M.lookup n (peRefs env) -> zeroExpr env base
    | Just fs <- M.lookup n (peShapes env) -> SRec [(f, zeroExpr env ft) | (f, ft) <- fs]
    | Just ((c, tys) : _) <- M.lookup n (peTypes env) -> foldl SApp (SVar c) (map (zeroExpr env) tys)
  _ -> strLit ""

validatePath :: PathEnv -> String -> Name -> [Name] -> [(Name, Ty)] -> Either String ()
validatePath _ _ _ [] _ = Right ()
validatePath env p shape (f : rest) fs = case lookup f fs of
  Nothing ->
    Left
      ( "path literal @" ++ p ++ ": " ++ shape ++ " has no field '" ++ f
          ++ "' (fields: " ++ intercalate ", " (map fst fs) ++ ")"
      )
  Just t
    | null rest -> Right ()
    | TCon sub [] <- t, Just fs' <- M.lookup sub (peShapes env) -> validatePath env p sub rest fs'
    | otherwise ->
        Left
          ( "path literal @" ++ p ++ ": field '" ++ f
              ++ "' is not a declared record shape -- cannot descend into it"
          )

-- the schema: flatten every leaf under the root alias that can go on
-- the wire, each entry
--
--   { path   = "a.b",
--     tag    = "int" | "str" | "bool" | "enum" | "wire",
--     wire   = fn s -> <the leaf, through its codec>,
--     unwire = fn w s -> <s with the leaf decoded from w> or the Err }
--
-- "enum" is a declared sum type of bare constructors, "wire" any other
-- leaf with a codec (a list, a tuple, a sum with fields).  Text reaches a
-- leaf through the SAME codec (std/lens hands `unwire` the text as a
-- WStr, and the decoders read numbers, booleans and bare constructors
-- from text), so the string tier cannot disagree with the typed one and
-- a bad value is an Err, never a guess.  A leaf with no codec (a
-- function) is typed-tier-only.  visited guards against a (declared)
-- recursive shape cycle.
schemaFor :: PathEnv -> String -> Name -> Either String SExpr
schemaFor env p root = SList . map (schemaEntry env) <$> schemaLeaves env p [root] [] (peShapes env M.! root)

schemaLeaves :: PathEnv -> String -> [Name] -> [Name] -> [(Name, Ty)] -> Either String [([Name], String, Ty)]
schemaLeaves env p visited pre fs = concat <$> mapM leaf fs
  where
    leaf (f, TCon sub [])
      | Just fs' <- M.lookup sub (peShapes env) =
          if sub `elem` visited
            then
              Left
                ( "schema @" ++ p ++ ": shape " ++ sub
                    ++ " recursively contains itself -- cannot flatten"
                )
            else schemaLeaves env p (sub : visited) (pre ++ [f]) fs'
    leaf (f, t) = case wireable env [] t of
      Right () -> pure [(pre ++ [f], leafTag env t, t)]
      Left _ -> pure []

leafTag :: PathEnv -> Ty -> String
leafTag env t = case t of
  TCon "Int" [] -> "int"
  TCon "String" [] -> "str"
  TCon "Bool" [] -> "bool"
  TCon n [] | Just cs <- M.lookup n (peTypes env), all (null . snd) cs -> "enum"
  _ -> "wire"

schemaEntry :: PathEnv -> ([Name], String, Ty) -> SExpr
schemaEntry env (segs, tag, t) =
  SRec
    [ ("path", strLit (intercalate "." segs)),
      ("tag", strLit tag),
      ("wire", SLam ["s"] (SApp (encExpr env t) (SProj (SVar "s") segs))),
      ("unwire", SLam ["w", "s"] (appVar "wireAnd" [SApp (decExpr env t) (SVar "w"), SLam ["x"] (SApp (SVar "Ok") (SUpd (SVar "s") [(segs, SVar "x")]))]))
    ]

exprChildren :: SExpr -> [SExpr]
exprChildren e = case e of
  SMark _ a -> [a]
  SApp a b -> [a, b]
  SLam _ b -> [b]
  SBlock ss fin -> concatMap sChildren ss ++ [fin]
  SCase sc arms -> sc : map snd arms
  SBin _ a b -> [a, b]
  SUnary _ a -> [a]
  SProj a _ -> [a]
  STup xs -> xs
  SList xs -> xs
  SRec fs -> map snd fs
  SUpd a us -> a : map snd us
  SStrI segs -> [x | SegExpr x <- segs]
  SWith _ p _ b -> [p, b]
  SPerform _ _ _ as -> as
  SHandle arms b -> map shBody arms ++ [b]
  SExit x -> [x]
  SStage l b -> [l, b]
  SDelay x -> [x]
  SForce x -> [x]
  _ -> []
  where
    sChildren (SBind _ _ x) = [x]
    sChildren (SBindPat _ x) = [x]
    sChildren (SUnit x) = [x]

descendExpr :: PathEnv -> SExpr -> SExpr
descendExpr env e = case e of
  SMark o a -> SMark o (goE a)
  SApp a b -> SApp (goE a) (goE b)
  SLam x b -> SLam x (goE b)
  SBlock ss fin -> SBlock (map stmt ss) (goE fin)
  SCase sc arms -> SCase (goE sc) [(pt, goE x) | (pt, x) <- arms]
  SBin o a b -> SBin o (goE a) (goE b)
  SUnary o a -> SUnary o (goE a)
  SProj a f' -> SProj (goE a) f'
  STup xs -> STup (map goE xs)
  SList xs -> SList (map goE xs)
  SRec fs -> SRec [(f', goE x) | (f', x) <- fs]
  SUpd a us -> SUpd (goE a) [(f', goE x) | (f', x) <- us]
  SStrI segs -> SStrI (map seg segs)
  SWith m p c b -> SWith m (goE p) c (goE b)
  SPerform fwd ef op as -> SPerform fwd ef op (map goE as)
  SHandle arms b -> SHandle [arm { shBody = goE (shBody arm) } | arm <- arms] (goE b)
  SExit x -> SExit (goE x)
  SStage l b -> SStage (goE l) (goE b)
  SDelay x -> SDelay (goE x)
  SForce x -> SForce (goE x)
  _ -> e
  where
    goE = expandExpr env
    stmt (SBind x xs rhs) = SBind x xs (goE rhs)
    stmt (SBindPat pt rhs) = SBindPat pt (goE rhs)
    stmt (SUnit rhs) = SUnit (goE rhs)
    seg (SegExpr x) = SegExpr (goE x)
    seg s = s
