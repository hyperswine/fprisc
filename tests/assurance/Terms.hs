-- Intent: typed expressions with an answer worked out here, in Haskell, from the
-- written semantics (docs/2026-11-26-V1-SEMANTICS.md) and never from the
-- compiler. A Row says how one form is written, what it needs and what it means;
-- Forms.hs is the table of them. This module makes terms from any such table,
-- evaluates them, writes them out and offers smaller ones, all by type.
module Terms where

import Data.Bits (shiftR, xor)
import Data.Char (isAlpha, isDigit, ord)
import Data.List (intercalate, nub)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import qualified Data.Set as Set
import Data.Word (Word64)

-- ---- types and values --------------------------------------------------------

-- TV is a row's type variable; a term has none left
data Ty = TInt | TBool | TText | TRow | TShape | TI32 | TI64 | TF64
        | TList Ty | TOpt Ty | TPair Ty Ty | TMap Ty | TSorted Ty | TVec Ty | TV Int
  deriving (Eq, Ord, Show)

-- Text is bytes, one Char each. A map is its bindings in key order. A width is
-- the signed number it stands for.
data Value = N Integer | B Bool | T String | W Integer | D Double
           | L [Value] | C String [Value] | P Value Value | R Integer String | M [(Integer, Value)]
  deriving (Eq, Show)

some :: Value -> Value
some v = C "Some" [v]
none :: Value
none = C "None" []
option :: Maybe Value -> Value
option = maybe none some

-- what "{v}" prints (semantics section 5)
shown :: Value -> String
shown v = case v of
  N n -> show n
  B b -> show b
  T s -> s
  W n -> show n
  D d -> show d
  L vs -> "[" ++ intercalate ", " (map shown vs) ++ "]"
  P a b -> "(" ++ shown a ++ ", " ++ shown b ++ ")"
  R n s -> "{count = " ++ show n ++ ", name = " ++ s ++ "}"
  C c vs -> unwords (c : map part vs)
  M kvs -> shown (L [P (N k) w | (k, w) <- kvs])
  where
    part (N n) | n < 0 = "(" ++ show n ++ ")"
    part w@(C _ (_ : _)) = "(" ++ shown w ++ ")"
    part w = shown w

-- ---- meaning -----------------------------------------------------------------

-- How a case can end without a value. A trap is told by its number, or by the
-- kind of check that failed. Big gives the case up: its answer would be too
-- large or too long in the making to be worth running.
data Stop = Trap String | Leave Int Value | Big String deriving (Eq, Show)

data Run = Run { steps :: !Int, handlers :: !Int }
newtype Eval a = Eval { runEval :: Run -> (Either Stop a, Run) }
instance Functor Eval where fmap f m = m >>= pure . f
instance Applicative Eval where
  pure a = Eval (\s -> (Right a, s))
  mf <*> ma = mf >>= \f -> fmap f ma
instance Monad Eval where
  m >>= f = Eval $ \s -> case runEval m s of
    (Left stop, s') -> (Left stop, s')
    (Right a, s') -> runEval (f a) s'

stop :: Stop -> Eval a
stop why = Eval (\s -> (Left why, s))

-- the outcome of `m`, which has then happened
caught :: Eval a -> Eval (Either Stop a)
caught m = Eval $ \s -> case runEval m s of
  (Left (Big why), s') -> (Left (Big why), s')
  (r, s') -> (Right r, s')

tick :: Eval ()
tick = Eval $ \s -> if steps s <= 0 then (Left (Big "steps"), s) else (Right (), s { steps = steps s - 1 })

-- a number no other handler of the run has, so `exit` leaves its own
newHandler :: Eval Int
newHandler = Eval $ \s -> (Right (handlers s), s { handlers = handlers s + 1 })

bounded :: Value -> Eval Value
bounded v = if small v then pure v else stop (Big "size")
  where
    small w = case w of
      N n -> abs n < 2 ^ (2048 :: Int)
      T s -> length (take 4001 s) <= 4000
      L vs -> length (take 201 vs) <= 200 && all small vs
      C _ vs -> all small vs
      P a b -> small a && small b
      R n s -> small (N n) && small (T s)
      M kvs -> length kvs <= 200 && all (small . snd) kvs
      _ -> True

-- ---- forms -------------------------------------------------------------------

-- Ask always answers. Quit's handler may exit, and so may Pass's, whose arm may
-- perform a Quit further out: one handler that exits makes its effect one that no
-- function value may perform, all over the program.
data Eff = Ask | Pass | Quit deriving (Eq, Ord, Show, Enum, Bounded)

-- What a form is made of. A is worked out first, in the order the slots stand.
-- Code runs when the form says so; its kind says where it is written:
data Kind = Arm    -- in place, where it can use every name in scope
          | Local  -- in place, as the body of a local function
          | Fun    -- as a `fn`, passed to a function that may be given effects
          | Plain  -- as a `fn` that performs nothing
          | Calm   -- as a `fn` that cannot stop: when or how often it is called is not promised
          | Closed -- inside a definition of the form's own, so it has only its parameters
          | Top    -- as a top-level function with a signature
  deriving (Eq, Show)
data Slot = A Ty | Code Kind [Ty] Ty | Also Int Ty -- Also: code with slot n's names
          | Num Integer Integer | Pick [String] | Under Eff Ty
  deriving (Eq, Show)

data Got = V Value | Do ([Value] -> Eval Value) | K Integer | Word String
         | Held ((Value -> Eval Value) -> Eval Value) -- code to run under a handler

data Where = Everywhere | NativeOnly deriving (Eq, Show)

-- `text` and `defs` are templates: $0 is slot 0 written out, $1a the first name
-- slot 1 binds, $u a number no other form in the program has, $T0 the type that
-- type variable 0 stands for. `can` says the form itself may stop, or start an
-- actor: a `Calm` place has neither.
data Row = Row { name, family :: String, out :: Ty, ins :: [Slot], text :: String
               , defs :: [String], meaning :: [Got] -> Eval Value, can :: Bool, runs :: Where }
instance Eq Row where a == b = name a == name b
instance Show Row where show = name

data Expr = Var String Ty | Lit Ty Value | App Row Int [(Int, Ty)] [Arg] | Perform Eff Expr
  deriving (Eq, Show)
data Arg = E Expr | F [(String, Ty)] Expr | I Integer | S String deriving (Eq, Show)

typeOf :: Expr -> Ty
typeOf e = case e of
  Var _ t -> t
  Lit t _ -> t
  App r _ inst _ -> subst inst (out r)
  Perform _ _ -> TInt

subst :: [(Int, Ty)] -> Ty -> Ty
subst inst t = case t of
  TV n -> fromMaybe t (lookup n inst)
  TList a -> TList (subst inst a)
  TOpt a -> TOpt (subst inst a)
  TPair a b -> TPair (subst inst a) (subst inst b)
  TMap a -> TMap (subst inst a)
  TSorted a -> TSorted (subst inst a)
  TVec a -> TVec (subst inst a)
  _ -> t

match :: Ty -> Ty -> [(Int, Ty)] -> Maybe [(Int, Ty)]
match want have inst = case (want, have) of
  (TV n, _) -> case lookup n inst of
    Nothing -> Just ((n, have) : inst)
    Just t -> if t == have then Just inst else Nothing
  (TList a, TList b) -> match a b inst
  (TOpt a, TOpt b) -> match a b inst
  (TPair a b, TPair c d) -> match a c inst >>= match b d
  (TMap a, TMap b) -> match a b inst
  (TSorted a, TSorted b) -> match a b inst
  (TVec a, TVec b) -> match a b inst
  _ -> if want == have then Just inst else Nothing

variables :: Ty -> [Int]
variables t = case t of
  TV n -> [n]
  TList a -> variables a
  TOpt a -> variables a
  TPair a b -> variables a ++ variables b
  TMap a -> variables a
  TSorted a -> variables a
  TVec a -> variables a
  _ -> []

slotTypes :: Slot -> [Ty]
slotTypes slot = case slot of
  A t -> [t]
  Code _ bs t -> t : bs
  Also _ t -> [t]
  Under _ t -> [t]
  _ -> []

-- ---- evaluation --------------------------------------------------------------

data Env = Env { vars :: Map.Map String Value, held :: Map.Map Eff (Value -> Eval Value) }

eval :: Env -> Expr -> Eval Value
eval env e = tick >> case e of
  Var n _ -> maybe (error ("no value for " ++ n)) pure (Map.lookup n (vars env))
  Lit _ v -> pure v
  Perform eff a -> eval env a >>= fromMaybe (error "no handler") (Map.lookup eff (held env))
  App r _ _ args -> mapM got (zip (ins r) args) >>= meaning r >>= bounded
  where
    got (Under eff _, E body) = pure (Held (\h -> eval env { held = Map.insert eff h (held env) } body))
    got (_, E a) = V <$> eval env a
    got (_, F bs body) = pure (Do (\vs -> eval env { vars = Map.union (Map.fromList (zip (map fst bs) vs)) (vars env) } body))
    got (_, I n) = pure (K n)
    got (_, S w) = pure (Word w)

-- the value or the trap of a term whose only free name is x
outcome :: Integer -> Expr -> Either Stop Value
outcome x e = fst (runEval (eval (Env (Map.singleton "x" (N x)) Map.empty) e) (Run 20000 0))

-- ---- writing out -------------------------------------------------------------

typeText :: Ty -> String
typeText t = case t of
  TInt -> "Int"; TBool -> "Bool"; TText -> "String"; TRow -> "H.Row"; TShape -> "H.Shape"
  TI32 -> "I32"; TI64 -> "I64"; TF64 -> "F64"
  TList a -> "(List " ++ typeText a ++ ")"
  TOpt a -> "(Option " ++ typeText a ++ ")"
  TPair a b -> "(" ++ typeText a ++ ", " ++ typeText b ++ ")"
  TVec a -> "(Vector " ++ typeText a ++ ")"
  TMap a -> "(Hm.Map Int " ++ typeText a ++ ")"
  TSorted a -> "(Sm.SortedMap Int " ++ typeText a ++ ")"
  TV n -> error ("open type variable " ++ show n)

literal :: Ty -> Value -> String
literal t v = case (t, v) of
  (TI32, W n) -> "(I32.truncN " ++ number n ++ ")"
  (TI64, W n) -> "(I64.truncN " ++ number n ++ ")"
  (TF64, D d) -> float d
  (TMap a, M kvs) -> "(Hm.fromList H.low Ord.int " ++ literal (TList (TPair TInt a)) (L [P (N k) w | (k, w) <- kvs]) ++ ")"
  (TSorted a, M kvs) -> "(Sm.fromList Ord.int " ++ literal (TList (TPair TInt a)) (L [P (N k) w | (k, w) <- kvs]) ++ ")"
  (TVec a, L vs) -> "(Vector.fromList " ++ literal (TList a) (L vs) ++ ")"
  (_, N n) -> number n
  (_, B b) -> show b
  (_, T s) -> quoted s
  (TRow, R n s) -> "{count = " ++ number n ++ ", name = " ++ quoted s ++ "}"
  (TList a, L vs) -> "[" ++ intercalate ", " (map (literal a) vs) ++ "]"
  (TOpt a, C "Some" [w]) -> "(Some " ++ literal a w ++ ")"
  (TOpt _, C "None" []) -> "None"
  (TPair a b, P p q) -> "(" ++ literal a p ++ ", " ++ literal b q ++ ")"
  (TShape, C "Dot" []) -> "H.Dot"
  (TShape, C c ws) -> "(H." ++ unwords (c : zipWith literal (shapeFields c) ws) ++ ")"
  _ -> error ("no literal for " ++ show (t, v))
  where
    number n = if n < 0 then "(" ++ show n ++ ")" else show n
    -- the literal's own digits, or the exact ratio of two whole numbers
    float d
      | isNaN d = "(0.0 / 0.0)"
      | isInfinite d = if d > 0 then "(1.0 / 0.0)" else "((0.0 - 1.0) / 0.0)"
      | isNegativeZero d = "(0.0 * (0.0 - 1.0))"
      | d < 0 = "(0.0 - " ++ float (negate d) ++ ")"
      | otherwise = plain (show d)
    plain s = if 'e' `elem` s then "(F64.ofInt " ++ show (truncate (read s :: Double) :: Integer) ++ ")" else s

shapeFields :: String -> [Ty]
shapeFields c = fromMaybe [] (lookup c [("Bar", [TInt]), ("Box", [TInt, TList TInt]), ("Tag", [TText, TBool])])

-- a text's bytes as a literal; bytes above 127 stand as the characters they encode
quoted :: String -> String
quoted s = "\"" ++ concatMap escape s ++ "\""
  where
    escape c = case c of
      '"' -> "\\\""; '\\' -> "\\\\"; '\n' -> "\\n"; '\t' -> "\\t"; '{' -> "\\{"
      _ -> [c]

-- a term's text and the definitions it needs in front of it
render :: Expr -> (String, [String])
render e = case e of
  Var n _ -> (n, [])
  Lit t v -> (literal t v, [])
  Perform eff a -> let (s, ds) = render a in ("(perform " ++ operation eff ++ " " ++ s ++ ")", ds)
  App r uid inst args ->
    let parts = zip3 [0 ..] (ins r) args
        body i = case args !! i of
          E a -> render a
          F _ a -> render a
          I n -> (literal TInt (N n), [])
          S w -> (w, [])
        binders i = case (ins r !! i, args !! i) of
          (_, F bs _) -> map fst bs
          _ -> []
        written i = case (ins r !! i, args !! i) of
          (Code k _ t, F bs _)
            | k `elem` [Fun, Plain, Calm] -> "(fn " ++ unwords (if null bs then ["_"] else map fst bs) ++ " -> " ++ fst (body i) ++ ")"
            | k == Top -> topName i
            | otherwise -> const (fst (body i)) t
          _ -> fst (body i)
        topName i = "t" ++ show uid ++ "_" ++ show i
        tops = [ unlines [ topName i ++ " : " ++ concatMap ((++ " -> ") . typeText . snd) bs ++ typeText (subst inst t) ++ " ."
                         , topName i ++ " " ++ unwords (map fst bs) ++ " = " ++ fst (body i) ++ "." ]
               | (i, Code Top _ t, F bs _) <- parts ]
        fill = template uid inst written binders
     in ("(" ++ fill (text r) ++ ")", concatMap (snd . body) [0 .. length args - 1] ++ tops ++ [unlines (map fill (defs r)) | not (null (defs r))])

operation :: Eff -> String
operation Ask = "Ask.ask"
operation Pass = "Pass.pass"
operation Quit = "Quit.quit"

template :: Int -> [(Int, Ty)] -> (Int -> String) -> (Int -> [String]) -> String -> String
template uid inst written binders = go
  where
    go ('$' : 'u' : rest) = show uid ++ go rest
    go ('$' : 'T' : d : rest) = typeText (subst inst (TV (digit d))) ++ go rest
    go ('$' : d : c : rest)
      | isDigit d, isAlpha c, not (continues rest) = (binders (digit d) !! (ord c - ord 'a')) ++ go rest
    go ('$' : d : rest) | isDigit d = written (digit d) ++ go rest
    go (c : rest) = c : go rest
    go [] = []
    digit d = ord d - ord '0'
    continues (c : _) = isAlpha c || isDigit c
    continues [] = False

-- ---- making terms ------------------------------------------------------------

newtype Gen a = Gen { runGen :: Word64 -> (a, Word64) }
instance Functor Gen where fmap f m = m >>= pure . f
instance Applicative Gen where
  pure a = Gen (\w -> (a, w))
  mf <*> ma = mf >>= \f -> fmap f ma
instance Monad Gen where m >>= f = Gen $ \w -> let (a, w') = runGen m w in runGen (f a) w'

-- splitmix64
below :: Int -> Gen Int
below n = Gen $ \w ->
  let s = w + 0x9E3779B97F4A7C15
      a = (s `xor` (s `shiftR` 30)) * 0xBF58476D1CE4E5B9
      b = (a `xor` (a `shiftR` 27)) * 0x94D049BB133111EB
   in (fromIntegral ((b `xor` (b `shiftR` 31)) `mod` fromIntegral (max 1 n)), s)

oneOf :: [a] -> Gen a
oneOf xs = (xs !!) <$> below (length xs)

chance :: Int -> Gen Bool
chance percent = (< percent) <$> below 100

-- Where a term stands: the names it may use, innermost first and each once; the
-- effects a handler answers there; whether it may stop, and whether Sol runs it.
data Place = Place { scope :: [(String, Ty)], effects :: [Eff], calm :: Bool, native :: Bool }

inside :: Kind -> [(String, Ty)] -> Place -> Place
inside kind bs place = case kind of
  Arm -> place { scope = names }
  Local -> place { scope = names, effects = filter (== Ask) (effects place) }
  Fun -> place { scope = names, effects = filter (== Ask) (effects place) }
  Plain -> place { scope = names, effects = [] }
  Calm -> place { scope = names, effects = [], calm = True }
  Closed -> place { scope = bs, effects = [] }
  Top -> place { scope = bs, effects = [] }
  where names = bs ++ [v | v@(n, _) <- scope place, n `notElem` map fst bs]

-- the types a type variable takes: values that print, compare and travel
elements :: [Ty]
elements = [TInt, TInt, TInt, TText, TBool, TPair TInt TText, TOpt TInt, TShape, TRow, TList TInt]

term :: [Row] -> Place -> Ty -> Int -> Gen Expr
term rows place want size = do
  early <- chance 8
  let known = [Var n t | (n, t) <- scope place, t == want]
      fits = [(r, inst) | r <- rows, not (calm place && can r), native place || runs r == Everywhere, Just inst <- [match (out r) want []]]
      families = nub (map (family . fst) fits)
      performs = [eff | want == TInt, eff <- effects place]
  useName <- chance 70
  perform <- chance 35
  if not (null performs) && perform && size > 0 then Perform <$> oneOf performs <*> term rows place TInt (size - 1)
    else if (size <= 0 || early) && not (null known) && useName then oneOf known
    else if size <= 0 || null fits then built (chance 60) (Lit want <$> value want 2)
    else do
      chosen <- oneOf families
      (r, inst) <- oneOf [f | f <- fits, family (fst f) == chosen]
      form rows place r inst size
  where
    -- a small structure holds names of the scope more often than constants alone
    built often constantly = do
      go <- often
      case [(r, inst) | r <- rows, name r `elem` makers, Just inst <- [match (out r) want []]] of
        (r, inst) : _ | go -> form rows place r inst 0
        _ -> constantly
    makers = ["list-literal", "some", "pair", "record", "shape-box", "vector-from-list", "sorted-from-list", "map-from-list"]

form :: [Row] -> Place -> Row -> [(Int, Ty)] -> Int -> Gen Expr
form rows place r inst0 size = do
  uid <- below 1000000
  inst <- foldl (\have n -> have >>= \inst -> case lookup n inst of
                   Just _ -> pure inst
                   Nothing -> (\t -> (n, t) : inst) <$> oneOf elements)
                (pure inst0) (nub (concatMap variables (concatMap slotTypes (ins r))))
  let holders = length [() | s <- ins r, not (null (slotTypes s))]
  shares <- split (size - 1) holders
  let go _ [] _ = pure []
      go done (slot : rest) ks = do
        let (k, ks') = case (slotTypes slot, ks) of { (_ : _, first : others) -> (first, others); _ -> (0, ks) }
            code kind bs t = F bs <$> term rows (inside kind bs place) (subst inst t) k
        arg <- case slot of
          A t -> E <$> term rows place (subst inst t) k
          Code kind ts t -> do
            names <- distinct (length ts)
            code kind (zip names (map (subst inst) ts)) t
          Also i t -> case (ins r !! i, done !! i) of
            (Code kind _ _, F bs _) -> code kind bs t
            _ -> error ("Also names no code: " ++ name r)
          Under eff t -> E <$> term rows place { effects = nub (eff : effects place) } (subst inst t) k
          Num lo hi -> I . (lo +) . fromIntegral <$> below (fromIntegral (hi - lo + 1))
          Pick ws -> S <$> oneOf ws
        (arg :) <$> go (done ++ [arg]) rest ks'
  App r uid inst <$> go [] (ins r) shares

-- names from a small pool, so that code often binds a name again
distinct :: Int -> Gen [String]
distinct 0 = pure []
distinct n = do
  others <- distinct (n - 1)
  pick <- oneOf [v | v <- ["a", "b", "c", "d", "k", "n", "v", "x", "y"], v `notElem` others]
  pure (pick : others)

split :: Int -> Int -> Gen [Int]
split _ 0 = pure []
split n 1 = pure [max 0 n]
split n k = do
  first <- below (max 0 n + 1)
  rest <- split (n - first) (k - 1)
  at <- below k
  pure (take at rest ++ [first] ++ drop at rest)

value :: Ty -> Int -> Gen Value
value t depth = case t of
  TInt -> N <$> integer
  TBool -> B <$> chance 50
  TText -> T <$> oneOf texts
  TRow -> R <$> integer <*> oneOf texts
  TShape -> do
    c <- oneOf ["Dot", "Bar", "Box", "Tag"]
    C c <$> mapM (`value` (depth - 1)) (shapeFields c)
  TI32 -> W . wrap 32 <$> integer
  TI64 -> W . wrap 64 <$> integer
  TF64 -> D <$> oneOf [0, 1, 1.5, -2.25, 0.1, 3, 1.0e10, 1.0e300, -0.0, 0 / 0, 1 / 0, -1 / 0, 0.49999999999999994, 4503599627370497]
  TList a -> L <$> (below (if depth > 0 then 5 else 2) >>= \n -> sequence (replicate n (value a (depth - 1))))
  TOpt a -> chance 25 >>= \empty -> if empty then pure none else some <$> value a (depth - 1)
  TPair a b -> P <$> value a (depth - 1) <*> value b (depth - 1)
  TMap a -> bindings a
  TSorted a -> bindings a
  TVec a -> value (TList a) depth
  TV n -> error ("open type variable " ++ show n)
  where
    bindings a = do
      ks <- below 5 >>= \n -> sequence (replicate n (toInteger <$> below 9))
      M <$> mapM (\k -> (,) k <$> value a (depth - 1)) (Set.toAscList (Set.fromList ks))
    integer = chance 80 >>= \near -> if near then oneOf [0, 1, 2, 3, 4, 5, 7, -1, -2, -5, 10, 100]
      else oneOf ([s * (2 ^ b + d) | s <- [1, -1], b <- [30, 31, 32, 62, 63, 64 :: Int], d <- [-1, 0, 1]] ++ [10 ^ (30 :: Int)])

-- "", separators, spaces at the ends, digits, letters of both cases and 2, 3 and
-- 4 byte characters, as bytes
texts :: [String]
texts = ["", "a", "b", "ab", "a,b", "a,,b", ",", " p q ", "x\ny\n", "0", "42", "-7", "Mix Ed", "aaa",
         "\xCF\x80", "\xE6\xB0\xB4\&a", "\xF0\x9F\x8C\xB1"]

wrap :: Int -> Integer -> Integer
wrap bits n = (n + half) `mod` (2 * half) - half where half = 2 ^ (bits - 1)

-- ---- smaller terms -----------------------------------------------------------

-- the free names of a term and the effects it performs outside a handler of its own
needs :: Expr -> (Set.Set (String, Ty), Set.Set Eff)
needs e = case e of
  Var n t -> (Set.singleton (n, t), Set.empty)
  Lit _ _ -> (Set.empty, Set.empty)
  Perform eff a -> let (ns, effs) = needs a in (ns, Set.insert eff effs)
  App r _ _ args -> mconcat (zipWith part (ins r) args)
  where
    part (Under eff _) (E a) = let (ns, effs) = needs a in (ns, Set.delete eff effs)
    part _ (E a) = needs a
    part _ (F bs a) = let (ns, effs) = needs a in (Set.filter ((`notElem` map fst bs) . fst) ns, effs)
    part _ _ = (Set.empty, Set.empty)

allowed :: Place -> Expr -> Bool
allowed place e = all (`elem` scope place) (Set.toList ns) && all (`elem` effects place) (Set.toList effs)
  && not (calm place && stops e)
  where
    (ns, effs) = needs e
    stops t = case t of
      App r _ _ args -> can r || or (concat [case a of { E b -> [stops b]; F _ b -> [stops b]; _ -> [] } | a <- args])
      Perform _ a -> stops a
      _ -> False

-- Every position of a term, the term's own first: where it stands, whether
-- working the term out is sure to come to it, what is there, and the term with
-- something else there.
spots :: Place -> Expr -> [(Place, Bool, Expr, Expr -> Expr)]
spots place e = (place, True, e, id) : case e of
  App r uid inst args -> concat [ within (\new -> App r uid inst (take i args ++ [new] ++ drop (i + 1) args)) r slot arg
                                | (i, (slot, arg)) <- zip [0 ..] (zip (ins r) args) ]
  Perform eff a -> [(p, sure, t, Perform eff . back) | (p, sure, t, back) <- spots place a]
  _ -> []
  where
    within put r slot arg = case (slot, arg) of
      (Under eff _, E a) -> [(p, sure, t, put . E . back) | (p, sure, t, back) <- spots place { effects = nub (eff : effects place) } a]
      (_, E a) -> [(p, sure, t, put . E . back) | (p, sure, t, back) <- spots place a]
      (_, F bs a) -> [(p, False, t, put . F bs . back) | (p, _, t, back) <- spots (inside (kindOf r slot) bs place) a]
      _ -> []
    kindOf r slot = case slot of
      Code k _ _ -> k
      Also i _ -> case ins r !! i of { Code k _ _ -> k; _ -> Arm }
      _ -> Arm

-- every term one step smaller: at each position a part of the same type, a
-- plain value, or the same form with a plainer word of its own
smaller :: Place -> Expr -> [Expr]
smaller place whole = [back new | (at, _, e, back) <- spots place whole, new <- here at e]
  where
    here at e = case e of
      App r uid inst args -> plain ++ [p | p <- parts e, typeOf p == want, allowed at p]
        ++ [App r uid inst (take i args ++ [word] ++ drop (i + 1) args) | (i, (slot, arg)) <- zip [0 ..] (zip (ins r) args), word <- plainer slot arg]
      Perform _ a -> plain ++ [a | allowed at a]
      Lit t v -> Lit t <$> simpler v
      Var _ _ -> plain
      where
        want = typeOf e
        plain = [Lit want v | v <- take 1 (simplest want)] ++ [Var n t | (n, t) <- scope at, t == want, Var n t /= e]
    plainer (Num lo _) (I n) = [I lo | n /= lo]
    plainer (Pick ws) (S w) = [S w' | w' <- take 1 ws, w' /= w]
    plainer _ _ = []

-- the term with each of its forms, and the type it has there, put through a change
reform :: (Ty -> Row -> Row) -> Expr -> Expr
reform change e = case e of
  App r uid inst args -> App (change (typeOf e) r) uid inst [case a of { E b -> E (reform change b); F bs b -> F bs (reform change b); _ -> a } | a <- args]
  Perform eff a -> Perform eff (reform change a)
  _ -> e

parts :: Expr -> [Expr]
parts e = case e of
  App _ _ _ args -> concat [case a of { E b -> b : parts b; F _ b -> b : parts b; _ -> [] } | a <- args]
  Perform _ a -> a : parts a
  _ -> []

simplest :: Ty -> [Value]
simplest t = case t of
  TInt -> [N 0, N 1]
  TBool -> [B False, B True]
  TText -> [T "", T "a"]
  TRow -> [R 0 ""]
  TShape -> [C "Dot" []]
  TI32 -> [W 0]
  TI64 -> [W 0]
  TF64 -> [D 0]
  TList _ -> [L []]
  TOpt _ -> [none]
  TPair a b -> [P v w | v <- take 1 (simplest a), w <- take 1 (simplest b)]
  TMap _ -> [M []]
  TSorted _ -> [M []]
  TVec _ -> [L []]
  TV _ -> []

simpler :: Value -> [Value]
simpler v = case v of
  N n -> [N m | m <- [0, 1, n `quot` 2], abs m < abs n]
  B True -> [B False]
  T s | not (null s) -> T "" : [T "a" | s /= "a"]
  L vs -> [L (take i vs ++ drop (i + 1) vs) | i <- [0 .. length vs - 1]] ++ [L (take i vs ++ [w] ++ drop (i + 1) vs) | (i, u) <- zip [0 ..] vs, w <- simpler u]
  M kvs -> [M (take i kvs ++ drop (i + 1) kvs) | i <- [0 .. length kvs - 1]]
  P a b -> [P a' b | a' <- simpler a] ++ [P a b' | b' <- simpler b]
  R n s -> [R 0 "" | (n, s) /= (0, "")]
  C "Some" [w] -> none : [some w' | w' <- simpler w]
  C "Dot" [] -> []
  C c ws | c /= "None" -> C "Dot" [] : [C c (take i ws ++ [w] ++ drop (i + 1) ws) | (i, u) <- zip [0 ..] ws, w <- simpler u]
  W n -> [W m | m <- [0, 1], abs m < abs n]
  D d -> [D 0 | d /= 0]
  _ -> []

-- how much there is to read
weight :: Expr -> Int
weight e = case e of
  App _ _ _ args -> 3 + sum [case a of { E b -> weight b; F bs b -> length bs + weight b; I n -> length (show n); S w -> length w } | a <- args]
  Perform _ a -> 2 + weight a
  Var _ _ -> 1
  Lit _ v -> 1 + length (shown v)

features :: Expr -> [String]
features e = nub (case e of
  App r _ _ args -> name r : concat [case a of { E b -> features b; F _ b -> features b; _ -> [] } | a <- args]
  Perform eff a -> ("perform" ++ show eff) : features a
  _ -> [])

rowsOf :: Expr -> [Row]
rowsOf e = case e of
  App r _ _ args -> r : concat [case a of { E b -> rowsOf b; F _ b -> rowsOf b; _ -> [] } | a <- args]
  Perform _ a -> rowsOf a
  _ -> []
