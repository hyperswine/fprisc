-- Intent: What a function without a body does with the values it is given.
--
-- The linearity check (Frontend.Linearity) reads off a definition's body whether it
-- copies or loses a value of a type it does not know, an `a`, and asks its callers
-- for plain data there. A built-in has no body, and its type does not say: one that
-- took an element out of a vector would have the type of `Vector.Lin.get 0`, which
-- copies it. `rows` says it for each, for both front ends, since a built-in does
-- the same in the C runtime (runtime/vec.c, runtime/regions.inc) and in the Sol VM.
--
-- A function that is not listed is taken to do the worst: it gets plain data for
-- every type variable. That is what a program can know of a foreign function, of
-- which it has the signature alone; a built-in has a row of its own, and
-- tests/Diagnostics.hs fails where one is missing.
module Ownership.Primitives (givenTo, callsOnce, isListed, renderLinear, valuesTaken, rowLengths) where

import Data.List ( nub )
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Ownership.Shape

-- What becomes of a value of a type that such a function does not know.
data Fate
  = -- It has one owner after the call too: the result, what a function argument was
    -- given it for, or another actor. Nothing is asked of it.
    Moved
  | -- An owner is refused there: the constraint, made from the variable (`id` for
    -- "plain data", or one of the weaker `copiedOf` and `owesOf`), and what to say,
    -- given how a message names the function.
    Asks (String -> String) (String -> String)

data Row
  = -- a fate for each of the type variables of `valuesTaken`, in that order
    Variables [Fate]
  | -- The fate of this one argument, by its own shape and not by the function's type:
    -- `send actor (keep v)` sends plain data, though `v` is a vector and the actor
    -- takes vectors. What it gives back is not taken to be the argument.
    Argument Int Fate

-- What a function without a body asks for: its parameters, and the constraints on
-- their variables, with messages that call it `who`. What its function arguments hold
-- is apart from this (`callsOnce`).
givenTo :: String -> String -> [LShape] -> LShape -> ([LShape], [Demand])
givenTo name who ps r = case M.lookup name rows of
  Just (Argument i fate) -> ([if j == i then LVar (argument i) else p | (j, p) <- zip [0 ..] ps], ask (argument i) fate)
  Just (Variables fates) -> (ps, concat (zipWith ask variables (fates ++ repeat unknown)))
  Nothing -> (ps, concatMap (`ask` unknown) variables)
  where
    variables = valuesTaken ps r
    ask v fate = case fate of
      Moved -> []
      Asks constraint message -> [Demand (constraint v) (message who)]
    -- a variable that no type has: a source type's is a name, an inferred one's `?N`
    argument i = '#' : show i
    unknown = Asks id (++ " is known by its type alone, which does not say that it uses a value exactly once, so it cannot take a linear value there")

-- The type variables whose values a function with these parameters and this result
-- can have, in the order in which they first occur: those of its parameters, and of
-- what the functions in its result take. What a handle's mailbox takes is not one.
valuesTaken :: [LShape] -> LShape -> [String]
valuesTaken ps r = nub (concatMap values (ps ++ concat [qs | LFn _ _ qs _ <- functionsIn r]))
  where
    values s = case s of
      LVar v -> [v]
      LTupS ss -> concatMap values ss
      LRecS fs _ -> concatMap (values . snd) fs
      LCon n _ as | not (nonOwningCon n) -> concatMap values as
      LFn _ _ qs t -> concatMap values (qs ++ [t])
      _ -> []

-- Is it a built-in that has a row? One that has gives its function arguments all the
-- arguments of their types; of any other nothing is known.
isListed :: String -> Bool
isListed name = M.member name rows

-- how many variables each row speaks of, for the test that no row is missing
rowLengths :: M.Map String Int
rowLengths = M.map (\row -> case row of Variables fates -> length fates; Argument _ _ -> 1) rows

-- Does it call its function argument exactly once, whenever it returns? Only then
-- may that be a closure over a linear value. `spawnHeap` and `Sys.spawnInbox` are
-- not such: they can answer an `Err` and leave the body, and what it holds, unused.
-- Nor are Sol's `Defer.run`, whose work is dropped where its statement fails, and
-- `Stage.once`, which a resumed script answers from its journal.
callsOnce :: String -> Bool
callsOnce name = S.member name (S.fromList ["spawn", "spawnOn", "spawnCap", "spawnCapOn", "Sys.spawnApp", "Sys.arena", "Stmt.result", "Script.replayable"])

-- the message for rendering an owner (interpolation, str, print)
renderLinear :: String
renderLinear = "rendering counts as the linear value's one use and releases nothing; give its type a show that hands it back, (String, T)"

rows :: M.Map String Row
rows = M.fromList $
  -- Vector 1 a. The C knows an element as a word: where the word is in two places,
  -- its owner has a copy, and where the word is overwritten or its vector freed,
  -- nobody releases what it owned.
  [ (f, Variables [Moved])
    | f <- ["Vector.Lin.push", "Vector.Lin.len", "Vector.Lin.mapSame", "Vector.Lin.toList", "Vector.Lin.fromList",
            "Vector.Lin.split", "Vector.Lin.freeze", "Par.splitTail"] ]
  ++ [ ("Vector.Lin.map", Variables [Moved, Moved]) ] -- (a -> b) -> Vector 1 a -> Vector 1 b
  ++ [ (f, Variables [element what])
       | (f, what) <-
           [ ("Vector.Lin.get", staysToo),
             ("Vector.Lin.set", replaces),
             ("Vector.Lin.filter", turnedDown),
             ("Vector.Lin.free", "frees the vector and releases nothing that its elements own"),
             ("Vector.Lin.dup", "copies the elements"),
             ("Vector.Lin.copyInto", "copies the elements of one vector over those of the other") ] ]
  ++ [ -- (b -> a -> b) -> b -> Vector 1 a -> (b, Vector 1 a)
       ("Vector.Lin.fold", Variables [Moved, element "gives its function elements that stay in the vector too"]) ]
  -- Vector a, which is as linear as its elements: an operation that uses up the
  -- vector and gives each element on, once, moves them
  ++ [ (f, Variables [Moved]) | f <- ["Vector.fromList", "Vector.toList", "Vector.push"] ]
  ++ [ (f, Variables [Moved, Moved]) | f <- ["Vector.map", "Vector.fold"] ]
  ++ [ (f, Variables [persistent what])
       | (f, what) <-
           [ ("Vector.len", "answers the length and loses the elements"),
             ("Vector.get", "gives back one element and loses the others"),
             ("Vector.set", replaces), ("Vector.filter", turnedDown) ] ]
  -- List a: Sol's `map`, `filter` and `foldl` are what its List functions are made of
  ++ [ (f, Variables [Moved, Moved]) | f <- ["map", "foldl"] ]
  ++ [ ("filter", Variables [inList turnedDown]),
       ("!", Variables [inList "gives back one element and loses the others"]) ]
  -- (a -> a -> b) -> List a -> List a, and the same for a Vector 1 a: `b` is how the
  -- ordering says which comes first
  ++ [ ("sortListWith", Variables [inList ordered, order]), ("sortVecWith", Variables [element ordered, order]) ]
  -- Map 1 k v and FixedMap k v, under std/map and std/fixedmap. A key is looked up by
  -- comparing it, and the one given is dropped, so no key is ever a linear value.
  ++ [ (f, Variables [Moved, Moved])
       | f <- ["mapLinReserve", "mapLinSize", "mapLinCapacity", "fixedmapSize", "fixedmapCapacity", "fixedmapGrowable"] ]
  ++ [ (f, Variables [key, Moved]) | f <- ["mapLinSlot", "fixedmapSlot"] ]
  ++ [ (f, Variables [key, value "drops the value that it replaces"]) | f <- ["mapLinInsert", "fixedmapInsert"] ]
  ++ [ (f, Variables [key, value removed]) | f <- ["mapLinRemove", "fixedmapRemove"] ]
  ++ [ (f, Variables [entryKey removed, value removed]) | f <- ["mapLinRemoveAt", "fixedmapRemoveAt"] ]
  ++ [ (f, Variables [Moved, value "gives back a value that stays in the map too"]) | f <- ["mapLinValueAt", "fixedmapValueAt"] ]
  ++ [ (f, Variables [value "drops the value that it replaces", Moved]) | f <- ["mapLinSetAt", "fixedmapSetAt"] ] -- Int -> v -> Map 1 k v -> Map 1 k v
  ++ [ -- (v -> v -> v) -> k -> v -> Map 1 k v -> ...: a FixedMap can be full
       ("mapLinInsertWith", Variables [Moved, key]),
       ("fixedmapInsertWith", Variables [value "loses the value where the map is full", key]) ]
  ++ [ (f, Variables [Moved, entryKey entries, value entries]) | f <- ["mapLinFold", "fixedmapFold"] ] -- (s -> k -> v -> s) -> s -> ...
  ++ [ (f, Variables [entryKey stay, value stay]) | f <- ["mapLinToList", "fixedmapToList"], let stay = "gives back entries that stay in the map too" ]
  ++ [ (f, Variables [entryKey freed, value freed]) | f <- ["mapLinFree", "fixedmapFree"], let freed = "frees the map and releases nothing that its entries own" ]
  -- the nodes under a persistent map: two versions of it share what they have in common
  ++ [ (f, Variables [Asks id (++ " shares what a node holds between two versions of a map, so that cannot be a linear value")])
       | f <- ["nodeGet", "nodeWith", "nodeSet"] ]
  -- Only the body result is a value here. The mailbox parameter names
  -- a message type. Unlike sendLinear, an actor exit transfers no value.
  ++ [ (f, Variables [Asks id (++ " discards the actor body's result; consume its linear value inside the actor and return Unit")])
       | f <- ["spawn", "spawnOn", "spawnCap", "spawnCapOn", "spawnHeap", "Sys.spawnApp", "Sys.spawnInbox"] ]
  ++ [ ("sendLinear", Variables [Moved]) ]
  ++ [ ("send", Argument 1 (Asks copiedOf (const "send copies its message, so a linear value would have two owners; move it with sendLinear"))),
       -- ARC amendment A2: the message must be deeply immutable, so
       -- neither a Vector nor anything holding one (or any other
       -- linear value) is shared
       ("sendFrozen", Argument 1 (Asks id (const "sendFrozen shares its message without copying it and the receiver reads it while the sender keeps running, so it must be deeply immutable: a linear value (a Vector, or anything holding one) is refused; move it with sendLinear, or send a copy"))),
       ("Handle.answer", Argument 2 (Asks copiedOf (const "an answer is copied to the actor that asked, so a linear value would have two owners"))),
       -- std/typedactor's own step from a message that owes an answer
       -- to plain data: the one use, after which it may be copied
       ("Handle.message", Argument 0 (Asks copiedOf (const "Handle.message takes plain data: this value owns a resource"))) ]
  -- Regions and loops: the value or state is copied out of each turn's region, its
  -- owners with it, and the one in the region is gone. A request may not be: v1.0
  -- semantics section 10 has it answered in its own turn.
  ++ [ ("Sys.arena", Variables [Moved]), ("Stmt.result", Variables [Moved]),
       ("Sys.loop", Variables [state]),
       ("Sys.loopWith", Variables [Moved, state]) ] -- Vector 1 a -> s -> (s -> Vector 1 a -> (Bool, s, Vector 1 a)) -> ...
  -- v1.0 semantics section 10 (decided 26 Nov 2026): rendering, drop and send each
  -- counted as a linear value's one use and released nothing. `keep` is the one way
  -- to say that a value need not be counted any more.
  ++ [ ("str", Argument 0 (Asks id (const renderLinear))),
       ("print", Argument 0 (Asks id (const renderLinear))),
       ("drop", Argument 0 (Asks id (const "drop discards a linear value without releasing it; use the type's own consumer (Vector.Lin.free, close, BStr.free, ...)"))),
       ("keep", Argument 0 (Asks owesOf (const "keep copies a Reply, which then nobody counts; keep one for a later turn with std/typedactor's `later`"))) ]
  -- Sol's statements: a deferred, recorded or replayed result is given back once. The
  -- pieces of a list or a vector that lanes work on at the same time are cut out of
  -- it, and what the lanes answer is joined two by two.
  ++ [ (f, Variables [Moved]) | f <- ["Defer.run", "Defer.done", "Defer.value", "Plan.record", "Script.replayable", "Stage.once", "BStr.cat"] ]
  ++ [ (f, Variables [Moved, Moved]) | f <- ["SolPar.listRun", "SolPar.vectorRun", "SolPar.listRunGrain", "SolPar.vectorRunGrain"] ]
  -- A fold over a stream gives back what its function made of the state. Where reading
  -- fails, the `Err` comes without it, and nothing is left open: a file's writer
  -- closes with its statement (Sol.ScriptIO.closeRuntime), and the VM collects a store.
  -- Scripts thread a ByteWriter this way (sol/scripts/text/csv-to-jsonlines.sol).
  ++ [ (f, Variables [Moved]) | f <- ["Stream.foldChunks", "Stream.foldLines", "Stream.foldCsv"] ]
  -- those that read a value of any type, and hand nothing on
  ++ [ (f, Variables [reads']) | f <- ["logTo", "Debug.arcLive", "reg8", "reg32", "timeNow", "read", "Enum.toInt", "Enum.count", "Enum.succ", "Enum.pred", "run"] ]
  ++ [ ("write", Variables [reads', reads']) ]
  ++ [ (f, Variables [Asks id (++ " computes with its elements as numbers, so they cannot be linear values")])
       | f <- "Vector.Lin.mmul" : map ("Vector.Lin.Experimental." ++) ["zipAdd", "zipSub", "zipMul", "dot", "scale"] ]
  -- A page gives its model to its functions for each view and each event.
  ++ [ (f, Variables (replicate n (Asks id (++ " gives its model, and what its functions make of it, to them any number of times, so none of it can be a linear value"))))
       | (f, n) <- [("View.serve", 6), ("View.liveApp", 3)] ]
  -- a pointer under the type of another view of its memory (Frontend.MemoryLayout)
  ++ [ ("$cast", Variables [Moved]) ]
  where
    element = holds "an element" "; take the elements out with Vector.Lin.toList"
    persistent = holds "an element" "; take the elements out with Vector.toList"
    inList = holds "an element" "; take the list apart with a `case`"
    value = holds "a value" ""
    entryKey = holds "a key" ""
    key = entryKey "drops the key that it looks up"
    holds part instead what = Asks id (\who -> who ++ " " ++ what ++ ", so " ++ part ++ " cannot be a linear value there" ++ instead)
    staysToo = "gives back an element that stays in the vector too"
    replaces = "drops the element that it replaces"
    removed = "drops the entry that it removes"
    turnedDown = "drops the elements that its function turns down"
    ordered = "gives its ordering elements that stay where they are too"
    entries = "gives its function entries that stay in the map too"
    order = Asks id (++ " reads what its ordering gives back, so that cannot be a linear value")
    reads' = Asks id (++ " reads what it is given and releases nothing, so that cannot be a linear value")
    state = Asks owesOf (const "a loop's state is copied from turn to turn, so it cannot hold a request; answer the request in its own turn, or keep its Reply for later with std/typedactor's `later`")
