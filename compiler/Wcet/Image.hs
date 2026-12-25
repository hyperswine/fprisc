-- Wcet.Image: the longest path through functions of a linked RV32 image.
--
-- The input is what will run: objdump's listing of the linked ELF and its
-- symbols, so the C runtime's functions, the linker's relaxations and
-- every alignment are priced as they are. Each instruction has a fixed
-- cost (Wcet.Target), so a function's cost is the dearest path through its
-- control-flow graph, calls included.
--
-- What has no bound is an error with the reason, never a number: an
-- instruction the manifest does not price, an indirect jump, recursion, a
-- loop without a count. Only two kinds of path are left out, and each
-- leaves an assumption in the result, so the caller can say what the
-- number depends on:
--
--   SmallInts  the exact-Int slow paths: an Int operand or result outside
--              -2^30 .. 2^30-1 (a heap big integer);
--   NoTrap     the program stopping itself: `error`, an index out of range,
--              an exhausted heap.
--
-- A zero divisor needs no assumption. The program is compiled as Builtin,
-- which refuses a divisor it does not prove nonzero (Precond.refusals, v1.0
-- semantics §7 rule 3), so the division's trap is unreachable.
--
-- An exact-Int slow path in compiled code is a label the compiler names
-- (Wcet.Facts) and this module checks: the code there must go straight to
-- the runtime entry the compiler said it calls. In the runtime's own
-- `+ - * /` entries it is the call to the big-integer routine, which
-- runtime/prims.inc reaches only after the small case has failed.
module Wcet.Image
  ( Image (..), Instruction (..), readImage, Assumption (..), Line (..), Bound (..), boundOf, symbolAddress, iterations, smallLimit,
  ) where

import Control.Monad (foldM, forM, unless, when)
import Control.Monad.State.Strict (State, evalState, gets, modify)
import Data.Char (isDigit, isHexDigit, isSpace)
import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.IntMap.Strict as I
import qualified Data.IntSet as IS
import Data.List (isPrefixOf, nub, sort)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import qualified Data.Set as S
import Numeric (readHex, showHex)
import Wcet.Facts
import Wcet.Target (Price (..), Target, priceAt)

data Image = Image
  { imCode :: I.IntMap Instruction,
    imSymbols :: M.Map String Int, -- names with one address; C files may share a static name
    imNames :: I.IntMap [String], -- the symbols at an address
    imFunctions :: I.IntMap [String], -- those that are not places inside a function
    imTargets :: IS.IntSet -- every address a direct branch or jump names
  }

data Instruction = Instruction {inSize :: Int, inName :: String, inOperands :: [String]}
  deriving (Eq, Show)

-- `objdump -d -M no-aliases,numeric` and `readelf -sW` of one ELF (nm and
-- objdump do not list the labels an assembler was told to keep)
readImage :: String -> String -> Either String Image
readImage listing symbols = do
  let code = I.fromList (mapMaybe instruction (lines listing))
      names = mapMaybe symbol (lines symbols)
  when (I.null code) (Left "the image's listing has no instructions")
  when (null names) (Left "the image has no symbols")
  Right (Image code (M.mapMaybe single (M.fromListWith (++) [(n, [a]) | (n, a) <- names])) (I.fromListWith (++) [(a, [n]) | (n, a) <- names])
          (I.fromListWith (++) [(a, [n]) | (n, a) <- names, not (isLocal n)])
          (IS.fromList [t | Instruction _ name ops <- I.elems code, isDirect name, Just t <- [address =<< lastOf ops]]))
  where
    single as = case nub as of [a] -> Just a; _ -> Nothing
    -- "80000008:\t0f8000ef          \tjal\tx1,80000100 <spike_init>"
    instruction l = case splitTabs l of
      (a : word : name : rest) | Just at <- address . takeWhile (/= ':') =<< Just (trim a), ':' `elem` a, all isHexDigit (trim word), not (null (trim word)) ->
        Just (at, Instruction (length (trim word) `div` 2) (trim name) (operands (concat (take 1 rest))))
      _ -> Nothing
    operands s = [trim (takeWhile (/= '<') o) | o <- splitOn ',' (takeWhile (/= '#') s), not (null (trim o))]
    symbol l = case words l of
      [_, a, _, _, _, _, section, n] | Just at <- address a, all isDigit section, not ("$" `isPrefixOf` n) -> Just (n, at)
      _ -> Nothing
    splitTabs = splitOn '\t'
    splitOn c s = case break (== c) s of (a, _ : r) -> a : splitOn c r; (a, []) -> [a]

trim :: String -> String
trim = reverse . dropWhile isSpace . reverse . dropWhile isSpace

address :: String -> Maybe Int
address s = case readHex (fromMaybe s (strip "0x" s)) of [(n, "")] -> Just n; _ -> Nothing
  where strip p t = if p `isPrefixOf` t then Just (drop (length p) t) else Nothing

lastOf :: [a] -> Maybe a
lastOf xs = if null xs then Nothing else Just (last xs)

symbolAddress :: Image -> String -> Maybe Int
symbolAddress im n = M.lookup n (imSymbols im)

isBranch, isDirect :: String -> Bool
isBranch n = n `elem` ["beq", "bne", "blt", "bge", "bltu", "bgeu", "c.beqz", "c.bnez"]
isDirect n = isBranch n || n `elem` ["jal", "c.j", "c.jal"]

-- a name the assembler keeps for a place inside a function
isLocal :: String -> Bool
isLocal = (".L" `isPrefixOf`)

functionNames :: Image -> Int -> [String]
functionNames im a = I.findWithDefault [] a (imFunctions im)

-- the C compiler's copies of a function keep its name before a dot
baseName :: String -> String
baseName = takeWhile (/= '.')

showAt :: Image -> Int -> String
showAt im a = "0x" ++ showHex a "" ++ maybe "" (\n -> " in " ++ n) enclosing
  where enclosing = I.lookupLE a (imFunctions im) >>= lastOf . snd

-- Where control goes after an instruction: the next addresses in this
-- function, a function called first (with a tail call, instead), and
-- whether the function returns here.
data Flow = Flow {flNext :: [Int], flCall :: Maybe Int, flLeaves :: Bool}

flow :: Image -> Int -> Instruction -> Either String Flow
flow im a (Instruction size name ops)
  | isBranch name = do t <- target; Right (Flow [t, next] Nothing False)
  | name == "c.j" = target >>= jump
  | name == "c.jal" = target >>= callTo
  | name == "jal" = do
      t <- target
      case ops of "x0" : _ -> jump t; "x1" : _ -> callTo t; _ -> bad
  | name == "c.jr" = case ops of ["x1"] -> returns; _ -> bad
  | name == "c.jalr" = bad
  | name == "jalr" = case ops of
      ["x0", "0(x1)"] -> returns
      [rd, place] | (off, '(' : r) <- break (== '(') place, rs <- takeWhile (/= ')') r,
                    Just (Instruction 4 "auipc" [base, page]) <- I.lookup (a - 4) (imCode im),
                    -- nothing else arrives here with another value in the register
                    base == rs, not (IS.member a (imTargets im)), I.notMember a (imNames im),
                    Just p <- address page, [(o, "")] <- (reads off :: [(Int, String)]) ->
          let t = (a - 4 + p * 4096 + o) `mod` (2 ^ (32 :: Int))
           in case rd of "x0" -> jump t; "x1" -> callTo t; _ -> bad
      _ -> bad
  | otherwise = Right (Flow [next] Nothing False)
  where
    next = a + size
    target = maybe bad Right (address =<< lastOf ops)
    bad = Left ("an indirect jump at " ++ showAt im a ++ " (" ++ unwords (name : ops) ++ ")")
    returns = Right (Flow [] Nothing True)
    callTo t = Right (Flow [next] (Just t) False)
    jump t | null (functionNames im t) = Right (Flow [t] Nothing False)
           | otherwise = Right (Flow [] (Just t) True) -- a tail call

-- ---- bounds ---------------------------------------------------------------

data Assumption = SmallInts | NoTrap
  deriving (Eq, Ord, Show)

-- the greatest small Int on RV32; the least is -(smallLimit + 1)
smallLimit :: Integer
smallLimit = 2 ^ (30 :: Int) - 1

-- a cost of `once + each * k`, k the times the function's measured loop goes round
data Line = Line {once, each :: Price}
  deriving (Eq, Show)

data Bound = Bound
  { bnLine :: Maybe Line, -- Nothing: every path ends in a trap
    bnAssumes :: M.Map Assumption (S.Set String) } -- what was left out, and where
  deriving (Eq, Show)

-- how often a self tail call is made from this measure on entry
iterations :: LoopMeasure -> Integer -> Integer
iterations m entry
  | entry < lmFloor m = 0
  | otherwise = (entry - lmFloor m) `div` lmStep m + 1

-- functions that do not return (runtime/fpr.h declares each noreturn)
traps :: S.Set String
traps = S.fromList
  [ "fpr_panic", "fpr_cpanic", "fpr_cpanic_n", "fpr_cpanic_num", "fpr_trap", "fpr_trap_n", "fpr_trap_num", "fpr_trap_range",
    "fpr_exhausted", "fpr_actor_fail", "fpr_int_overflow_kernel", "fpr_div_zero_kernel",
    "fpr_prim_fn_error" ] -- `error`, whose body is fpr_panic

isTrap :: Image -> Int -> Bool
isTrap im t = any ((`S.member` traps) . baseName) (functionNames im t)

-- the runtime's exact + - * /: each calls a big-integer routine, bi_..., only
-- when an operand or the result is not small (runtime/prims.inc)
exactEntries :: S.Set String
exactEntries = S.fromList ["fpr_prim_fn__x2b", "fpr_prim_fn__x2d", "fpr_prim_fn__x2a", "fpr_prim_fn__x2f"]

type Memo = State (I.IntMap (Either String Bound))

-- The bound of the function at an address: from its first instruction to
-- its return, both included.
boundOf :: Target -> Image -> Facts -> Int -> Either String Bound
boundOf target im (Facts facts) entry = evalState (function IS.empty entry) I.empty
  where
    bySymbol = M.fromList [(ffSymbol f, f) | f <- facts]
    factsAt a = case mapMaybe (`M.lookup` bySymbol) (functionNames im a) of f : _ -> Just f; [] -> Nothing

    function :: IS.IntSet -> Int -> Memo (Either String Bound)
    function path a
      | IS.member a path = pure (Left ("recursion through " ++ called a))
      | otherwise = do
          known <- gets (I.lookup a)
          case known of
            Just b -> pure b
            Nothing -> do
              b <- body (IS.insert a path) a
              modify (I.insert a b)
              pure b

    called a = case functionNames im a of n : _ -> n; [] -> "0x" ++ showHex a ""

    body path start = do
      explored <- explore I.empty M.empty [start]
      pure $ do
        (nodes, assumes) <- explored
        when (M.member SmallInts assumes && maybe False ffBigLiteral mine) $
          Left (called start ++ " holds an Int literal outside the small range, where exact-Int arithmetic has no bound yet")
        line <- longest nodes start
        Right (Bound line assumes)
      where
        mine = factsAt start
        myNames = functionNames im start
        rare = I.fromList [(at, r) | Just f <- [mine], r <- ffRare f, Just at <- [symbolAddress im (rareLabel r)], alone at (rareLabel r), leadsTo at (rareCallee r), holds f (rareCause r)]
        -- == on two values is the Int case when the parameters they come from are Ints
        holds f cause = case cause of
          EqNotSmall ps -> and [take 1 (drop p (ffParameters f)) `elem` [[q] | q <- ffParameters f, paType q == Just "Int"] | p <- ps]
          _ -> True
        -- the instructions every path from which ends in a trap, with the trap:
        -- a failed check that first builds its message is one long trap
        doomed = settle (I.fromList [(a, t) | (a, Just (Flow _ (Just t) _)) <- I.toList shape, isTrap im t])
          where
            before = I.fromListWith (++) [(t, [a]) | (a, Just f) <- I.toList shape, t <- flNext f]
            settle done = grow done (I.keys done)
            grow done [] = done
            grow done (a : as) =
              let new = [(b, done I.! a) | b <- I.findWithDefault [] a before, I.notMember b done,
                         Just (Just (Flow ts _ False)) <- [I.lookup b shape], all (`I.member` done) ts]
               in grow (I.union done (I.fromList new)) (map fst new ++ as)
        shape = outline I.empty [start]
        outline seen [] = seen
        outline seen (a : as)
          | I.member a seen = outline seen as
          | otherwise =
              let f = I.lookup a (imCode im) >>= either (const Nothing) Just . flow im a
               in outline (I.insert a f seen) (maybe [] flNext f ++ as)
        -- no other place of this function has the same address
        alone at l = filter isLocal (I.findWithDefault [] at (imNames im)) == [l]
        -- the code at a label goes straight to a call of this function
        leadsTo at callee = case I.lookup at (imCode im) >>= \i -> either (const Nothing) (Just . (,) i) (flow im at i) of
          Just (_, Flow _ (Just t) _) -> callee `elem` functionNames im t
          Just (Instruction size name _, Flow [n] Nothing False) | n == at + size, not (isDirect name) -> leadsTo n callee
          _ -> False

        explore nodes assumes work = case work of
          [] -> pure (Right (nodes, assumes))
          a : rest
            | I.member a nodes -> explore nodes assumes rest
            | I.member a rare -> explore (I.insert a Nothing nodes) (assume SmallInts a "" assumes) rest
            | Just t <- I.lookup a doomed ->
                explore (I.insert a Nothing nodes) (if called t == "fpr_div_zero_kernel" then assumes else assume NoTrap a (called t) assumes) rest
            | otherwise -> case step a of
                Left e -> pure (Left e)
                Right (price, fl) -> case flCall fl of
                  Nothing -> explore (I.insert a (Just (price, flNext fl, flLeaves fl)) nodes) assumes (flNext fl ++ rest)
                  Just t
                    | any (`S.member` exactEntries) myNames && any ("bi_" `isPrefixOf`) (functionNames im t) ->
                        explore (I.insert a Nothing nodes) (assume SmallInts a (called t) assumes) rest
                    | otherwise -> do
                        inner <- function path t
                        case inner of
                          Left e -> pure (Left (via t e))
                          Right (Bound line theirs0) ->
                            let proved = maybe False (\f -> any (`elem` ffSmallCalls f) (functionNames im t)) mine
                                theirs = if proved && any (`S.member` exactEntries) (functionNames im t) then M.delete SmallInts theirs0 else theirs0
                                assumes' = M.unionWith S.union assumes theirs
                             in case line of
                                  Nothing -> explore (I.insert a Nothing nodes) (assume NoTrap a (called t) assumes) rest
                                  Just (Line p q)
                                    | q /= Price 0 0 -> pure (Left ("it calls " ++ called t ++ ", whose bound depends on its argument"))
                                    | otherwise -> explore (I.insert a (Just (plus price p, flNext fl, flLeaves fl)) nodes) assumes' (flNext fl ++ rest)

        via t e = e ++ (if called t `isWithin` e then "" else ", reached through " ++ called t)
        isWithin n e = n `elem` words (map (\c -> if c `elem` ",()" then ' ' else c) e)
        assume k a what = M.insertWith S.union k (S.singleton (showAt im a ++ (if null what then "" else " (" ++ what ++ ")")))

        step a = case I.lookup a (imCode im) of
          Nothing -> Left ("control reaches 0x" ++ showHex a "" ++ ", which is not code")
          Just i -> do
            price <- either (\e -> Left (e ++ " at " ++ showAt im a)) Right (priceAt target (toInteger a) (inSize i) (inName i))
            fl <- flow im a i
            Right (price, fl)

        -- The one loop with a count is the function's self tail call, whose
        -- every turn lowers its measure.
        counted h = do
          f <- mine
          l : _ <- Just [l | l <- ffSelfLoop f, symbolAddress im l == Just h, alone h l]
          m <- ffMeasure f
          Just (l `seq` fmap (iterations m) (lmMaximum m))

        longest nodes from = do
          let succs a = [t | Just (Just (_, ts, _)) <- [I.lookup a nodes], t <- ts]
              leaves a = or [l | Just (Just (_, _, l)) <- [I.lookup a nodes]]
          solve (I.map (fmap (\(p, _, _) -> p)) nodes) (IS.toList (I.keysSet nodes)) succs (\a -> if leaves a then Just (Line (Price 0 0) (Price 0 0)) else Nothing) from

        -- The dearest way from `from` out of these nodes: `out a` is the
        -- cost still to come when control leaves from a.
        solve prices nodes succs out from = do
          best <- foldM component I.empty (stronglyConnComp [(a, a, filter (`IS.member` inside) (succs a)) | a <- nodes])
          Right (fromMaybe Nothing (I.lookup from best))
          where
            inside = IS.fromList nodes
            priceOf a = fromMaybe Nothing (I.lookup a prices)
            onward best a = foldr dearer (out a) [fromMaybe Nothing (I.lookup t best) | t <- succs a, IS.member t inside]
            component best scc = case scc of
              AcyclicSCC a -> Right (I.insert a (add <$> priceOf a <*> onward best a) best)
              CyclicSCC as -> do
                let loop = IS.fromList as
                    entries = [a | a <- sort as, a == from || or [IS.notMember b loop && a `elem` succs b | b <- nodes]]
                h <- case entries of
                  [h] -> Right h
                  _ -> Left ("a loop with more than one entry at " ++ showAt im (minimum as))
                count <- maybe (Left ("the loop at " ++ showAt im h ++ " has no verified measure")) Right (counted h)
                let within a = [t | t <- succs a, t /= h, IS.member t loop]
                    back a = if h `elem` succs a then Just (Line (Price 0 0) (Price 0 0)) else Nothing
                    leaving a = foldr dearer (out a) [fromMaybe Nothing (I.lookup t best) | t <- succs a, IS.member t inside, IS.notMember t loop]
                unless (or [isJust (out a) || or [IS.notMember t loop | t <- succs a] | a <- as]) $
                  Left ("the loop at " ++ showAt im h ++ " has no exit")
                turn <- solve prices as within back h
                final <- solve prices as within leaving h
                let Line turnOnce turnEach = fromMaybe (Line (Price 0 0) (Price 0 0)) turn
                when (turnEach /= Price 0 0) (Left ("the loop at " ++ showAt im h ++ " holds another counted loop"))
                let total (Line p q) = case count of
                      Just k -> Line (plus p (times k turnOnce)) q
                      Nothing -> Line p (plus q turnOnce)
                Right (I.insert h (total <$> final) best)

    add p (Line q r) = Line (plus p q) r
    dearer Nothing y = y
    dearer x Nothing = x
    dearer (Just (Line a b)) (Just (Line c d)) = Just (Line (largest a c) (largest b d))

plus, largest :: Price -> Price -> Price
plus (Price a b) (Price c d) = Price (a + c) (b + d)
largest (Price a b) (Price c d) = Price (max a c) (max b d)

times :: Integer -> Price -> Price
times k (Price a b) = Price (k * a) (k * b)
