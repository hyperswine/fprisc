{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE DeriveGeneric, LambdaCase, TupleSections #-}

-- Intent: The vocabulary of the linearity check: what a value may own (`LShape`),
-- which types make it so (`Owners`), and what a use asks of it (`Demand`,
-- `Finding`). It knows neither the surface syntax nor the inference solver, so
-- the shape of a written type (Frontend.Linearity), of an inferred one
-- (Ownership.TypeShape) and of a built-in (Ownership.Primitives) are the same
-- thing, and Core's lint can compare against them.
--
-- Two rules hold throughout: a shape never says less than what a value may own
-- (`joinLShape` keeps the owners of both sides, an owner without known parts is
-- taken to own each of them), and a type variable is a possible owner until a call
-- says what it stands for.
module Ownership.Shape
  ( LShape (..),
    Body (..),
    Demand (..),
    Finding (..),
    Owners (..),
    noOwners,
    ofType,
    writtenName,
    isLin,
    hardLin,
    eraseVars,
    lvars,
    varsIn,
    partOf,
    handleTypes,
    nonOwningCon,
    lcon,
    lown,
    Uses (..),
    At,
    noUses,
    usesWithin,
    earlierUses,
    underNames,
    hasAnswer,
    demandCopyable,
    demandNoAnswer,
    copiedOf,
    copiedVar,
    owesOf,
    owesVar,
    demanded,
    onVariable,
    met,
    substL,
    substBy,
    renameVars,
    madeOf,
    isMade,
    makes,
    resultHolds,
    resultOf,
    parameterVars,
    resultAt,
    functionsAt,
    Way (..),
    matchWays,
    flows,
    matchL,
    bindingsL,
    demandOwnership,
    demandUse,
    joinLShape,
    projectOwnership,
    updateOwnership,
    signature,
    function,
    functionsIn,
    eachFunction,
    atFunctions,
    withFunctions,
    holder,
    ownersIn,
    callable,
    callables,
    calledAs,
    callableAt,
    fnVarPosition,
    fnVarNested,
    heldVar,
    heldItself,
    heldOf,
    heldOfVar,
    heldVarsAt,
    heldAt,
    atFinding,
  )
where

import Source.Span
import Control.Applicative ( (<|>) )
import Control.DeepSeq ( NFData )
import Data.List ( intercalate, isPrefixOf, nub, stripPrefix, union )
import Data.Maybe ( fromMaybe )
import GHC.Generics ( Generic )
import qualified Data.Set as S ( Set, empty, member )
import qualified Data.Map.Strict as M
    ( empty,
      filterWithKey,
      map,
      mapKeys,
      toList,
      findWithDefault,
      fromList,
      fromListWith,
      insert,
      lookup,
      union,
      unionWith,
      Map )

-- Preserve record fields instead of collapsing them to LL: projecting an
-- owned field moves the record, so we must also account for residual owners.
-- The Bool records an open row whose remaining fields are not yet known.
--
-- Ownership through polymorphism (docs/2026-10-17-OWNERSHIP-POLYMORPHISM.md):
--   LVar a    a value whose type is the type variable `a` of the enclosing
--             signature.  Inside that function it is POSSIBLY owned: used
--             exactly once it moves; used otherwise the function records
--             "a must be unrestricted", and every call that instantiates
--             `a` with an owned shape is refused.  At a call site the
--             callee's variables are instantiated from the actual argument
--             shapes, so `identity : a -> a` hands back the owner it was
--             given and `Box Token` matched against `Box x` binds x owned.
--   LCon n own as
--             a generic type applied to arguments of those shapes (a Box, a
--             Result, a List).  `own` says the type is itself linear-named
--             (`Connection 1 s`): owned whatever its arguments are, but its
--             arguments still instantiate, so a pattern on it binds a field
--             of type `s` to what `s` was given.  A linear-named type with
--             no arguments stays LL. A type with owners in its fields has
--             them as further arguments (`ofType`).
--   LAns      a `Reply`: used exactly once like any owned value, since a
--             request is answered once, but plain data, which `send` may
--             copy. `resource` tells the two apart.
--   LFn body held ps r
--             a function value. `ps` and `r` are what it takes and gives back,
--             so the result of a call is known however the function was reached
--             (a parameter, a field, a branch). `held` are the owners it holds:
--             a closure over one, or a partial application to one, is itself
--             used once. No parameters means that nothing is known of what it
--             takes. Only the source-level checker makes these: to the compiler
--             a function is unrestricted (Ownership.TypeShape.linShapeT).
data LShape
  = LU
  | LL
  | LTupS [LShape]
  | LRecS [(String, LShape)] Bool
  | LVar String
  | LCon String Bool [LShape]
  | LAns
  | LFn Body [LShape] [LShape] LShape
  deriving (Show, Eq, Generic)

-- What is known of the function behind a value. Of a parameter or a field, only
-- its type: it may call a function it is given more than once, and what it gives
-- back may hold whatever it was given. Of a definition or a lambda, the variables
-- of its parameters that have to be unrestricted.
data Body = Unknown | Known [Demand]
  deriving (Show, Eq, Generic)

-- a variable (or one of the weaker constraints on it, `copiedOf` and `owesOf`),
-- and what to say where it is given an owner
data Demand = Demand String String
  deriving (Show, Eq, Generic)

instance NFData LShape
instance NFData Body
instance NFData Demand

-- symbolic: a type variable may be instantiated with an owner, so it counts
isLin :: LShape -> Bool
isLin LL = True
isLin (LTupS ss) = any isLin ss
isLin (LRecS fs _) = any (isLin . snd) fs
isLin (LVar _) = True
isLin (LCon n own as) = own || (not (nonOwningCon n) && any isLin as)
isLin LAns = True
isLin (LFn _ held _ _) = any isLin held
isLin LU = False

-- Actor handles (Infer.Handles): the parameter is what the mailbox takes, not a
-- value held, so `Actor (Vector 1 Int)` is copied like any address. The shape
-- keeps it, so that what `receive` answers is still owned. A program cannot
-- declare a type of its own with one of these names and a parameter
-- (Frontend.Linearity.checkLinearity).
handleTypes :: [String]
handleTypes = ["Actor", "Self", "Reply", "Mailbox"]

-- Type constructors whose parameter describes a produced or received value
-- rather than an owned value held inside the container (`Inf a` is a
-- suspended computation whose payload is only created when forced).
nonOwningCon :: String -> Bool
nonOwningCon n = n == "Inf" || n `elem` handleTypes

-- owned whatever the type variables turn out to be
hardLin :: LShape -> Bool
hardLin = isLin . eraseVars

-- the shape with every type variable unrestricted (the builtins' view)
eraseVars :: LShape -> LShape
eraseVars = substL M.empty LU

-- the type variables a value of this shape may be owned through
lvars :: LShape -> [String]
lvars = nub . go
  where
    go = \case
      LVar v -> [v]
      LTupS ss -> concatMap go ss
      LRecS fs _ -> concatMap (go . snd) fs
      LCon n False _ | nonOwningCon n -> []
      LCon _ _ as -> concatMap go as
      LFn _ held _ _ -> concatMap go held
      _ -> []

-- every type variable in the shape, what a function takes and gives included
varsIn :: LShape -> [String]
varsIn = nub . go
  where
    go = \case
      LVar v -> [v]
      LTupS ss -> concatMap go ss
      LRecS fs _ -> concatMap (go . snd) fs
      LCon _ _ as -> concatMap go as
      LFn _ held ps r -> concatMap go (held ++ ps ++ [r])
      _ -> []

-- a generic type whose arguments carry no ownership is unrestricted; a
-- function inside is kept, since a call to it may answer an owner
lcon :: String -> [LShape] -> LShape
lcon n as | any tells as = LCon n False as
lcon _ _ = LU

-- is there anything in the shape that a call or a pattern could need?
tells :: LShape -> Bool
tells = \case
  LFn {} -> True
  LTupS ss -> any tells ss
  LRecS fs _ -> any (tells . snd) fs
  s@(LCon n _ as) -> isLin s || (not (nonOwningCon n) && any tells as)
  s -> isLin s

-- a linear-named generic type: owned, its arguments kept for instantiation
lown :: String -> [LShape] -> LShape
lown _ [] = LL
lown n as = LCon n True as

-- Which types of a program make a value linear, for the source-level checker;
-- Frontend.LinearTypes.owners reads it off the declarations.
data Owners = Owners
  { -- declared so: `T = Type 1 (...)`
    declaredOwners :: S.Set String,
    -- What a value of a type holds in its fields, besides the values of its type
    -- parameters: a shape for each kind of owner there, in one order for each type.
    heldOwners :: M.Map String [LShape]
  }

noOwners :: Owners
noOwners = Owners S.empty M.empty

-- The shape of a value of a type at these arguments.
--
-- A type holds the owners in its fields as it holds an argument: a value of
-- `W = Type (W (Vector 1 Int))` is as linear as a `Box (Vector 1 Int)`, so it has
-- the same kind of shape, a type applied to an owner, and every rule for the
-- second (counting, what a pattern binds, a join, what `send` may copy) is the
-- rule for the first. Treating W as plain data let a program use its vector twice.
ofType :: Owners -> String -> [LShape] -> LShape
ofType owners n as
  | n == "Reply", not (null as) = LAns -- its parameter is what the answer is, not a value held
  | n `S.member` declaredOwners owners = lown name (as ++ held)
  | otherwise = lcon name (as ++ held)
  where
    held = M.findWithDefault [] n (heldOwners owners)
    -- A program may name a type of its own as a handle, if it has no parameter. What
    -- that one holds is held, so its shape must not have the handle's name; this one
    -- looks the same in a message (`heldNote`).
    name = if null as && nonOwningCon n then n ++ "@" else n

-- instantiate: every type variable to its binding, or to `dflt`. What the
-- parameters of a known function hold, and a variable it asks something of, are
-- the function's own, and stay.
substL :: M.Map String LShape -> LShape -> LShape -> LShape
substL b dflt = substBy (\v -> M.findWithDefault dflt v b)

substBy :: (String -> LShape) -> LShape -> LShape
substBy at = go
  where
    go = \case
      LVar v -> at v
      LTupS ss -> LTupS (map go ss)
      LRecS fs open -> LRecS [(f, go t) | (f, t) <- fs] open
      LCon n True as -> LCon n True (map go as)
      LFn body held ps r -> let under = inside body ps in LFn body (nub (concatMap (ownersIn . go) held)) (map under ps) (under r)
      LCon n False as -> lcon n (map go as)
      s -> s
    inside body ps = case body of
      Known asks | own@(_ : _) <- [demanded w | Demand w _ <- asks] ++ parameterVars ps -> substBy (\v -> if v `elem` own then LVar v else at v)
      _ -> go

-- the shape with other names for its variables, in what its functions ask too
renameVars :: (String -> String) -> LShape -> LShape
renameVars at = go
  where
    go s = case s of
      LVar v -> LVar (at v)
      LTupS ss -> LTupS (map go ss)
      LRecS fs open -> LRecS [(f, go t) | (f, t) <- fs] open
      LCon n own as -> LCon n own (map go as)
      LFn body held ps r -> LFn (asking body) (map go held) (map go ps) (go r)
      _ -> s
    asking body = case body of
      Known asks -> Known [Demand (onVariable at v) message | Demand v message <- asks]
      Unknown -> Unknown

-- what a declared shape's type variables are, given the actual shape
matchL :: LShape -> LShape -> [(String, LShape)]
matchL decl s = [(v, t) | (v, _, t) <- matchWays decl s]

-- The same, and which way each goes: the actual value `Gives` what the variable
-- stands for, or `Takes` it, where the variable is in what a function is given.
data Way = Gives | Takes deriving (Eq)

matchWays :: LShape -> LShape -> [(String, Way, LShape)]
matchWays = go Gives
  where
    go way = \cases
      (LVar v) s -> [(v, way, s)]
      (LTupS as) (LTupS bs) | length as == length bs -> concat (zipWith (go way) as bs)
      (LRecS fs _) (LRecS gs _) -> concat [go way t u | (f, t) <- fs, Just u <- [lookup f gs]]
      (LCon n _ as) (LCon m _ bs) | n == m, length as == length bs -> concat (zipWith (go way) as bs)
      (LFn _ held ps r) s -> concat [(v, way, holder [s]) : [(madeOf v, way, holder (makes s)) | callable v] | LVar v <- held] ++ through way ps r s
      decl s | s == LU || unknownOwner s -> [(v, way, s) | v <- varsIn decl]
             | otherwise -> []
    -- where one takes more, the other's result stands for a function, which
    -- holds what was in the arguments before it
    through way as a f@(LFn body _ bs _)
      | null as || null bs = []
      | otherwise = concat (zipWith (go (if way == Gives then Takes else Gives)) as bs)
          ++ go way (function Unknown [] (drop (length bs) as) a) (function body (resultHolds f now) later (resultOf f))
      where (now, later) = splitAt (length as) bs
    through _ _ _ _ = []

-- What reaches the variables of these two shapes where a value of the second is
-- given to what takes the first.
flows :: LShape -> LShape -> [(String, LShape)]
flows taker given = [(v, t) | (v, Gives, t) <- matchWays taker given] ++ [(v, t) | (v, Takes, t) <- matchWays given taker]

-- Owned, with no parts to tell which of them are: each is taken to be.
unknownOwner :: LShape -> Bool
unknownOwner s = case s of
  LL -> True
  LVar _ -> True
  LCon n _ _ -> n == eitherOf
  _ -> False

-- what a part of it is that the shape does not have
partOf :: LShape -> LShape
partOf s = if unknownOwner s then s else LU

bindingsL :: [LShape] -> [LShape] -> M.Map String LShape
bindingsL decl actual = M.fromListWith joinLShape (concat (zipWith matchL decl actual))

-- an obligation on a shape: owned for sure is an error; owned only if a
-- type variable is instantiated with an owner becomes a constraint on that
-- variable (an obligation the clause checker collects, never an error)
demandOwnership :: LShape -> String -> [Finding]
demandOwnership s msg
  | hardLin s = [Violation Nothing (msg ++ if hasAnswer s then answerHint else heldNote s)]
  | isLin s = [RequireUnrestricted v | v <- lvars s]
  | otherwise = []

-- A linear name used K times where once is required: `demandOwnership`, and
-- then what to do about it. The count alone does not say that a linear value
-- has to be ended, nor that the first use takes it (reader study, 25 December
-- 2026: with only the count, a reader printed an unused vector, and freed the
-- result of a free). The advice comes after the note on why the value is
-- linear, and a request keeps its own hint, which already says what to do.
demandUse :: LShape -> String -> Int -> [Finding]
demandUse s msg k
  | hardLin s = [Violation Nothing (msg ++ if hasAnswer s then answerHint else heldNote s ++ useAdvice k)]
  | otherwise = demandOwnership s msg

useAdvice :: Int -> String
useAdvice 0 = ". A linear value cannot be left: pass it to a function that takes it, or end it with the function that frees it (Vector.Lin.free for a linear vector)"
useAdvice _ = ". The first use takes the value, and after it the name holds nothing: remove the other use(s), or go on with a value the first use returns"

answerHint :: String
answerHint = ". A request is answered exactly once: reply to it, pass it on, or give it up with std/typedactor's `unanswered`"

-- A type that is linear through a field does not say so where it is declared, so
-- an error about its value names the type and what it holds. `ofType` writes an
-- owner in a field without arguments, which `lown` never does.
heldNote :: LShape -> String
heldNote shape = case notes shape of
  note : _ -> note
  [] -> ""
  where
    notes s = case s of
      LTupS ss -> concatMap notes ss
      LRecS fs _ -> concatMap (notes . snd) fs
      LCon n own as -> ["; " ++ spelled n ++ " is linear because a field of it holds a " ++ spelled m | not own, LCon m True [] <- as] ++ concatMap notes as
      LFn _ held _ _ -> concatMap notes held
      _ -> []
    spelled n = "`" ++ writtenName (takeWhile (/= '@') n) ++ "`" -- a module's is `T@HASH`

-- `Vector 1` and `Map 1` are aliases of types of the prelude, and an alias is replaced
-- before any check. A message names the type as programs write it.
writtenName :: String -> String
writtenName n = case n of
  "VectorLin" -> "Vector 1"
  "MapLin" -> "Map 1"
  _ -> n

-- Does a value of this shape hold a `Reply` for sure?
hasAnswer :: LShape -> Bool
hasAnswer s = case s of
  LAns -> True
  LTupS ss -> any hasAnswer ss
  LRecS fs _ -> any (hasAnswer . snd) fs
  LCon n own as -> (own || not (nonOwningCon n)) && any hasAnswer as
  LFn _ held _ _ -> any hasAnswer held
  _ -> False

-- The obligation of a copying `send`: the message may owe an answer (the copy
-- is the request now, and the sender's use is counted), but not own a resource.
-- A closure's type does not say what it holds, so one that holds a `Reply`
-- would arrive unnoticed: refused like a resource.
demandCopyable :: LShape -> String -> [Finding]
demandCopyable s msg
  | resource (eraseVars s) = [Violation Nothing msg]
  | isLin s = [RequireUnrestricted (copiedOf v) | v <- lvars s]
  | otherwise = []
  where
    resource t = case t of
      LL -> True
      LTupS ss -> any resource ss
      LRecS fs _ -> any (resource . snd) fs
      LFn _ held _ _ -> any isLin held
      LCon n own as -> own || (not (nonOwningCon n) && any resource as)
      _ -> False

-- the constraint "v is copied into a message", beside "v must be unrestricted"
copiedOf :: String -> String
copiedOf v = "->copied:" ++ v

copiedVar :: String -> Maybe String
copiedVar r = case splitAt (length (copiedOf "")) r of
  (p, v) | p == copiedOf "" -> Just v
  _ -> Nothing

-- The constraint "v may not owe an answer", beside the two others: from a loop
-- over a state of type `v`, which may own a resource.
owesOf :: String -> String
owesOf v = "->owes:" ++ v

owesVar :: String -> Maybe String
owesVar r = case splitAt 7 r of
  ("->owes:", v) -> Just v
  _ -> Nothing

-- What a function parameter that holds `v` makes: an owner of its own in the
-- closures it gives back (`mk k = b = Box k; fn n -> free b + n`), which the type
-- of `mk` does not say. It may be called more than once, but each closure is used
-- once. The name of a variable, not of a constraint.
madeOf :: String -> String
madeOf v = if isPrefixOf made v then v else made ++ v
  where made = "->made:"

isMade :: String -> Bool
isMade = isPrefixOf (madeOf "")

-- the owners that a call of this function makes for the functions in its result,
-- beside those that it holds or is given
makes :: LShape -> [LShape]
makes f = case f of
  LFn body held ps r -> filter (all (`notElem` concatMap varsIn ps ++ parameterVars ps) . varsIn) $ ownMade body held ++ case body of
    Known _ -> concat [ownersIn g ++ makes g | g <- functionsIn r]
    _ -> []
  _ -> []

ownMade :: Body -> [LShape] -> [LShape]
ownMade body held = case body of
  Known asks -> concat [[LL | v == heldVar] ++ [LVar w | Just w <- [heldOfVar v]] | Demand v _ <- asks]
  Unknown -> [LVar (madeOf v) | LVar v <- held, callable v]

-- what a function in the result of this one holds, or this one given only `args`
resultHolds :: LShape -> [LShape] -> [LShape]
resultHolds f args = case f of
  LFn body held _ _ -> nub (held ++ concatMap ownersIn args ++ ownMade body held)
  _ -> []

-- What this function gives back. Of an unknown one, a function in there may hold
-- all that it could.
resultOf :: LShape -> LShape
resultOf f = case f of
  LFn Unknown _ ps r -> atFunctions (\_ _ -> resultHolds f ps) r
  LFn _ _ _ r -> r
  _ -> LU

-- the variable any of the three constraints is on, and the constraint on another
demanded :: String -> String
demanded r = fromMaybe r (copiedVar r <|> owesVar r)

onVariable :: (String -> String) -> String -> String
onVariable f r
  | r == heldVar = r
  | Just v <- copiedVar r = copiedOf (f v)
  | Just v <- owesVar r = owesOf (f v)
  | Just v <- heldOfVar r = heldOf (f v)
  | otherwise = f r

-- what is wrong with giving the variables of a function's demands these shapes
met :: M.Map String LShape -> Demand -> [Finding]
met b (Demand r message)
  | Just v <- owesVar r = on v demandNoAnswer
  | Just v <- copiedVar r = on v demandCopyable
  | otherwise = on r demandOwnership
  where on v demand = maybe [] (`demand` message) (M.lookup v b)

demandNoAnswer :: LShape -> String -> [Finding]
demandNoAnswer s msg
  | hasAnswer s = demandOwnership s msg
  | otherwise = [RequireUnrestricted (owesOf v) | isLin s, v <- lvars s]

-- What inference knows and a shape read off the syntax does not: the type of
-- each use of a generic name (a definition, a constructor or a local function),
-- and of each lambda and local function. A use is found by its definition and
-- the innermost source mark it stands in; several may share those, and are in the
-- order in which they are written (Frontend.Traverse.tellApart). A function is found
-- by its definition and Frontend.Traverse.functionKey, which it shares with no
-- other unless there is no mark at all. `bodiesOf` is each definition's own type
-- in the variables these are in, which relates them to those of its signature: one
-- for all its clauses, or one for each. A type becomes a shape when the checker
-- asks for it.
type At = (Maybe String, Maybe SourceOffset)
data Uses = Uses
  { usesOf :: M.Map String (M.Map At [LShape]),
    functionsOf :: M.Map (Maybe String, (Maybe SourceOffset, Int, [String])) [LShape],
    bodiesOf :: M.Map String [LShape]
  }
  deriving (Generic)

instance NFData Uses

noUses :: Uses
noUses = Uses M.empty M.empty M.empty

-- The Sol REPL keeps the definitions of earlier lines without inferring them
-- again, so it keeps this of them too: what of it is theirs, and that added to
-- what a later line gives.
usesWithin :: (String -> Bool) -> Uses -> Uses
usesWithin kept (Uses uses functions bodies) =
  Uses (M.map (within fst) uses) (within fst functions) (M.filterWithKey (\n _ -> kept n) bodies)
  where within owner = M.filterWithKey (\at _ -> maybe False kept (owner at))

earlierUses :: Uses -> Uses -> Uses
earlierUses (Uses uses functions bodies) (Uses uses' functions' bodies') =
  Uses (M.unionWith M.union uses uses') (M.union functions functions') (M.union bodies bodies')

-- the same with these definitions under other names: a statement gets its name
-- after inference there
underNames :: M.Map String String -> Uses -> Uses
underNames names (Uses uses functions bodies) =
  Uses (M.map (M.mapKeys (first name)) uses) (M.mapKeys (first name) functions) bodies
  where
    name = fmap (\n -> M.findWithDefault n n names)
    first f (a, b) = (f a, b)

-- A case result must retain ownership from every live arm. In particular an
-- unrestricted first arm cannot erase a linear closure returned by a later arm.
joinLShape :: LShape -> LShape -> LShape
joinLShape a b | a == b = a
joinLShape LU b = b
joinLShape a LU = a
joinLShape (LCon "Inf" False [a]) (LCon "Inf" False [b]) = lcon "Inf" [joinLShape a b]
joinLShape a b | handle a = b | handle b = a
  where handle s = case s of LCon n False _ -> n `elem` handleTypes; _ -> False
joinLShape (LVar a) (LVar b) | a == b = LVar a
joinLShape (LCon n o as) (LCon m p bs) | n == m, n /= eitherOf, length as == length bs = (if o || p then LCon n True else lcon n) (zipWith joinLShape as bs)
joinLShape (LTupS as) (LTupS bs) | length as == length bs = LTupS (zipWith joinLShape as bs)
joinLShape (LRecS as ar) (LRecS bs br) = LRecS (M.toList (M.unionWith joinLShape (M.fromList as) (M.fromList bs))) (ar || br)
-- Two functions: the join may be either, holds what either holds, and stays
-- symbolic, instead of collapsing to a sure owner (a case returning one of two
-- callback parameters). One that returns a function where the other takes one
-- more parameter asks for things that have no place among those of the join.
joinLShape a@(LFn f hs ps r) b@(LFn g ks qs s) = LFn body (union hs ks `union` made) taken given
  where
    -- an unknown body cannot say that the function makes an owner
    made = concat [makes x | body == Unknown, x@(LFn (Known _) _ _ _) <- [a, b]]
    body = case (f, g) of
      (Known ds, Known es) | length ps == length qs -> Known (union ds es)
      _ -> Unknown
    (taken, given)
      | length ps == length qs = (zipWith joinLShape ps qs, joinLShape r s)
      | length ps > length qs = (ps, r)
      | otherwise = (qs, s)
-- Shapes with nothing in common. An owner for sure is one whichever it is; a
-- type variable makes the value owned where it stands for an owner.
joinLShape a b
  | hardLin a || hardLin b = LL
  | isLin a || isLin b = LCon eitherOf False (union (parts a) (parts b))
  | otherwise = LU
  where
    parts = \case
      LCon n _ as | n == eitherOf -> as
      s -> [s | isLin s]

-- the constructor of such a join: no type has this name
eitherOf :: String
eitherOf = "|"

projectOwnership :: [String] -> LShape -> ([Finding], LShape)
projectOwnership [] sh = ([], sh)
projectOwnership (field : path) sh = case sh of
  LRecS fs open ->
    let residual = [f | (f, s) <- fs, f /= field, isLin s]
        errs = concat [demandOwnership s ("record projection discards linear field(s) " ++ show residual ++ "; destructure all owned fields together") | (f, s) <- fs, f /= field, isLin s]
          ++ concat [demandOwnership sh "cannot project from an owned record with an open row; its remaining owners are unknown" | open]
        (nested, result) = projectOwnership path (fromMaybe LU (lookup field fs))
     in (errs ++ nested, result)
  _ -> (if unknownOwner sh then demandOwnership sh "cannot project from an owned record with an open row; its remaining owners are unknown" else [], partOf sh)

updateOwnership :: [String] -> LShape -> LShape -> ([Finding], LShape)
updateOwnership [] new old =
  (demandOwnership old "record update discards an owned field; destructure and consume it before replacement", new)
updateOwnership (field : path) new sh =
  let (fs, open) = case sh of LRecS old row -> (old, row); _ -> ([], unknownOwner sh)
      (errs, result) = updateOwnership path new (fromMaybe LU (lookup field fs))
      unknown = concat [demandOwnership sh "cannot replace an unknown field in an owned open record; its ownership is unknown" | open, field `notElem` map fst fs]
   in (unknown ++ errs, LRecS (M.toList (M.insert field result (M.fromList fs))) open)

-- Callable ownership (docs/2026-11-09-CALLABLE-OWNERSHIP.md).
--
-- A function-typed PARAMETER of a definition is symbolic, exactly like a
-- type variable: the argument may be a single-use closure (one that
-- captured an owner), so a body that calls or copies the parameter more
-- than once, or never uses it, records "this callable must be
-- unrestricted" and every call passing a linear closure there is refused.
-- What it may hold is the variable "->i", i being the parameter's position
-- (no source type variable can be spelled so). A function type NESTED in a
-- parameter (`((Int -> Int), Int)`, a record field, a `List (Int -> Int)`) is
-- symbolic too; its variable is named by the path to it, "->0.1". Those of a
-- local function or a lambda end in a name of its own ("->0@LOCAL"), so they
-- are never an enclosing function's. The parameters of a function in a result
-- are named the same way, by the path to it ("->0@=1").
--
-- A function is one of all the parameters its type has, those of a function it
-- returns included: `T -> (Int -> Int)` takes a `T` and an `Int`, and given the
-- `T` alone it holds it, as a partial application does.
signature :: LShape -> ([LShape], LShape)
signature = go []
  where
    go ps (LFn _ _ qs@(_ : _) r) = go (ps ++ qs) r
    go ps r = (callables "" ps, eachFunction (\path s -> case s of LFn body _ qs t -> LFn body [LVar heldVar] (callables (resultAt path) qs) t; _ -> s) r)

-- these parameters with a variable at each function type in them
callables :: String -> [LShape] -> [LShape]
callables local = zipWith (\i -> atFunctions (\path _ -> [LVar (callableAt i ++ concatMap (('.' :) . show) path ++ own)])) [0 ..]
  where own = if null local then "" else '@' : local

-- the name of a place in a result
resultAt :: [Int] -> String
resultAt path = '=' : intercalate "." (map show path)

-- the variables of these parameters' functions: what they hold, and what they make
parameterVars :: [LShape] -> [String]
parameterVars ps = nub [w | v <- concatMap varsIn ps, callable v, w <- [v, madeOf v]]

-- one parameter, with a variable at each function type in it, and in what those
-- functions take
calledAs :: String -> Int -> LShape -> LShape
calledAs local = named . callableAt
  where
    own = if null local then "" else '@' : local
    named at = eachFunction $ \path s -> case s of
      LFn body _ ps r ->
        let here = at ++ concatMap (('.' :) . show) path
         in LFn body [LVar (here ++ own)] (zipWith (\j -> named (here ++ '/' : show j)) [0 :: Int ..] ps) r
      _ -> s

-- what the parameter in this position holds
callableAt :: Int -> String
callableAt i = "->" ++ show i

-- the shape with this done to each function in it, given the path to it
eachFunction :: ([Int] -> LShape -> LShape) -> LShape -> LShape
eachFunction f = go []
  where
    go path s = case s of
      LFn {} -> f path s
      LTupS ss -> LTupS (each path ss)
      LRecS fs open -> LRecS (zip (map fst fs) (each path (map snd fs))) open
      LCon n own as -> LCon n own (each path as)
      _ -> s
    each path = zipWith (\j -> go (path ++ [j])) [0 :: Int ..]

-- the shape with what each function in it holds given by its path and what it held
atFunctions :: ([Int] -> [LShape] -> [LShape]) -> LShape -> LShape
atFunctions f = eachFunction $ \path s -> case s of
  LFn body held ps r -> LFn body (f path held) ps r
  _ -> s

-- A type's shape with each function in it as the value's own shape has it.
withFunctions :: LShape -> LShape -> LShape
withFunctions t s = case (t, s) of
  (LFn {}, LFn {}) -> s
  (LFn body _ ps r, _) -> LFn body (ownersIn s) ps r
  (LTupS ts, LTupS ss) | length ts == length ss -> LTupS (zipWith withFunctions ts ss)
  (LRecS fs open, LRecS gs _) -> LRecS [(f, maybe u (withFunctions u) (lookup f gs)) | (f, u) <- fs] open
  (LCon n own ts, LCon m _ ss) | n == m, length ts == length ss -> LCon n own (zipWith withFunctions ts ss)
  _ -> t

callable :: String -> Bool
callable = isPrefixOf "->"

-- the position of the parameter such a variable is in
fnVarPosition :: String -> Maybe Int
fnVarPosition v = case splitAt 2 (fromMaybe v (stripPrefix (madeOf "") v)) of
  ("->", rest) | [(i, _)] <- reads (takeWhile (`notElem` ".@") rest) -> Just i
  _ -> Nothing

-- is it inside a parameter, rather than the parameter itself?
fnVarNested :: String -> Bool
fnVarNested v = '.' `elem` takeWhile (/= '@') v

-- a value that takes no parameters is no function
function :: Body -> [LShape] -> [LShape] -> LShape -> LShape
function _ _ [] r = r
function body held ps r = LFn body held ps r

-- A function type nested in a RESULT (`Token -> ((Int -> Int), Int)`) is
-- this variable.  A call binds it to the owners the closure may hold: the
-- owned arguments, and an owner of the callee's own when its body returns a
-- single-use closure there (the callee then carries heldVar among its
-- obligations).  Unbound, it is unrestricted.
heldVar :: String
heldVar = "->held"

-- A definition of no parameters whose value is such a closure (`c = mk 7`).
heldItself :: String
heldItself = "->itself"

-- A body whose result, at a function position, holds a closure over a
-- SYMBOLIC owner (a parameter of type `a`, a callable parameter) records
-- heldOf v: a call's result then holds whatever the call passed for v.
heldOf :: String -> String
heldOf v = heldVar ++ ":" ++ v

heldOfVar :: String -> Maybe String
heldOfVar r = case splitAt (length heldVar + 1) r of
  (p, v) | p == heldVar ++ ":" -> Just v
  _ -> Nothing

-- the symbolic owners a body's result holds at the declared function
-- positions (see heldAt)
heldVarsAt :: LShape -> LShape -> [String]
heldVarsAt decl body = case (decl, body) of
  (LFn _ held _ _, b) | LVar heldVar `elem` held -> lvars b
  (LTupS ds, LTupS bs) | length ds == length bs -> concat (zipWith heldVarsAt ds bs)
  (LRecS ds _, LRecS bs _) -> concat [heldVarsAt d b | (f, d) <- ds, Just b <- [lookup f bs]]
  (LCon n _ ds, LCon m _ bs) | n == m, length ds == length bs -> concat (zipWith heldVarsAt ds bs)
  _ -> []

-- Does a body's result hold an owner for sure at a position where the
-- declared result has a function type?  Then the function's result is a
-- single-use closure even when its arguments are unrestricted.
heldAt :: LShape -> LShape -> Bool
heldAt decl body = case (decl, body) of
  (LFn _ held _ _, b) | LVar heldVar `elem` held -> hardLin b
  (LTupS ds, LTupS bs) | length ds == length bs -> or (zipWith heldAt ds bs)
  (LRecS ds _, LRecS bs _) -> or [heldAt d b | (f, d) <- ds, Just b <- [lookup f bs]]
  (LCon n _ ds, LCon m _ bs) | n == m, length ds == length bs -> or (zipWith heldAt ds bs)
  _ -> False

-- The functions in a declared result: the path to each, its parameters, and what
-- a body has in that place.
functionsAt :: LShape -> LShape -> [([Int], [LShape], LShape)]
functionsAt = go []
  where
    go path decl body = case decl of
      LFn _ _ qs _ -> [(path, qs, body)]
      LTupS ds -> each path ds $ case body of LTupS bs | length bs == length ds -> bs; _ -> repeat (partOf body)
      LRecS ds _ -> each path (map snd ds) [case body of LRecS bs _ -> fromMaybe LU (lookup f bs); _ -> partOf body | (f, _) <- ds]
      LCon n _ ds -> each path ds $ case body of LCon m _ bs | n == m, length bs == length ds -> bs; _ -> repeat (partOf body)
      _ -> []
    each path ds bs = concat (zipWith3 (\i -> go (path ++ [i])) [0 ..] ds bs)

-- The owners a value holds: those of a function, or an owned value itself. A
-- closure over several values holds them all, distinct type variables included,
-- so a generic helper that builds a closure over its argument constrains that
-- argument rather than failing outright.
ownersIn :: LShape -> [LShape]
ownersIn (LFn _ held _ _) = held
ownersIn s = [s | isLin s]

-- a function of which only what it holds is known
holder :: [LShape] -> LShape
holder ss = LFn Unknown (nub (concatMap ownersIn ss)) [] LU

-- the functions in a value: a handle for messages that are functions has none
functionsIn :: LShape -> [LShape]
functionsIn s = case s of
  LFn {} -> [s]
  LTupS ss -> concatMap functionsIn ss
  LRecS fs _ -> concatMap (functionsIn . snd) fs
  LCon n _ as | not (nonOwningCon n) -> concatMap functionsIn as
  _ -> []

-- `Unsettled`: a name has several types under one mark, and which of them the use
-- there has could matter
data Finding = RequireUnrestricted String | Violation (Maybe SourceOffset) String | Unsettled
  deriving (Eq,Ord,Show)
atFinding :: SourceOffset -> Finding -> Finding
atFinding offset (Violation Nothing message)=Violation (Just offset) message
atFinding _ finding=finding
