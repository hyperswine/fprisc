{-# LANGUAGE LambdaCase #-}
-- Codegen.LowerTyped: typed Core -> native typed CFGs, for the first class
-- of checked functions (P2 typed lowering, slice 1:
-- docs/2026-11-08-P2-TYPED-LOWERING-SLICE-1.md).
--
-- The admitted class now includes polymorphic tagged signatures, products,
-- strings, lists, closures and vector builders/pair-free reads (slice 3).
-- Unsupported forms are refused with a reason. The typed plan shares the
-- native emission core and is checked against erased lowering before becoming
-- authoritative; optimized and ownership/region exemptions remain explicit.
-- Pattern evaluation and failure order follow Core.Typed.Erase, with typed
-- leaves and binder identities retained through planning.
module Codegen.LowerTyped (lowerFn, planCore, lowerRegionFn, planRegionCore, Layout (..), Rewrites (..), KernelSites, allRewrites, noRewrites, rewriteErased) where

import Compiler.DataLayout (tupWideBase, smallTupleLayouts)
import Core.Opt.PairReturns (productWorkerWidth)
import Core.Syntax (packName)
import Core.Typed.VariantReturns (isVariantTwin)
import Control.Monad (guard)
import qualified Data.Set as S
import Core.Region.Syntax (Hook (..), hookName)
import qualified Core.Region.Syntax as R
import qualified Codegen.Lower as Lower
import Codegen.IR
import Codegen.Lower (Prim, Reason, L, Cx (..), lowerEntry, refuse, ended, newBlock, newBlock1,
  open, suspend, resume, emit, emitDo, close, coerce, asVal, asInt, asPred, unify, calleeOf, isPrimName,
  lowerGlobal, nullaryValue, arithOps, cmpOps, isStaticNominalTid)
import Codegen.Policy
import Core.Identity (BinderId (..), Namespace (..))
import Core.Primitives (entryTickName)
import Core.Opt.Normalize (normIn)
import Core.Opt.Pipeline (buildStringsIn)
import qualified Data.Set as RS
import Core.Syntax (Core (..), Prog)
import Core.Typed.Syntax hiding (Local)
import qualified Core.Typed.Syntax as T
import Control.Monad (when)
import Control.Monad.Except (throwError)
import Data.List (intercalate, isPrefixOf, nub, sort, sortOn)
import Control.Monad (foldM)
import Core.Typed.Layout (recordShapes, closedRowShape)
import Compiler.VectorLayout (builderRuntimeName)
import qualified Core.VectorRead as Read
import Type.Relation (fieldType)
import Type.Syntax (Type)
import qualified Data.Map.Strict as M

-- The constructor facts a Bool pattern needs, from the closed program
-- (the same layout authority erasure reads).
data Layout = Layout
  { layoutConstructor :: String -> Maybe (Int, Int, Int),
    layoutConstructors :: [String],
    layoutRecords :: M.Map [String] Int, -- record field names (sorted) -> shape id
    layoutI64 :: String -> [Int] } -- C6 stage 3c: a constructor's fields declared I64, stored raw

-- A local the lowering bound: a checked binder, or a scrutinee the match
-- plan names (erasure's fresh `scrut`).
data Key = KBinder BinderId | KScrut Int | KField BinderId | KFact String deriving (Eq, Ord, Show)

-- The planned body: the shapes erasure produces for S1, with typed leaves.
data TE
  = PRef Key
  | PGlobal String
  | PInt Integer
  | PBool Bool
  | PApp String [TE]
  | PTick
  | PIf TE TE TE
  | PLet Key TE TE
  | PErr String
  | PEqInt TE Integer -- erased `(==) scrutinee n`
  | PTag Int Int TE -- erased `CTagEq tid variant scrutinee`
  | PMk Int Int [TE] -- erased `CMk tid variant fields` (slice 3d)
  | PProj Int TE -- erased `CProj index value`
  | PStr String -- erased `CStr s` (slice 3d: an atom's name; 3e: a string literal)
  | PStrEq TE String -- erased `(==) scrutinee "s"` (a string pattern)
  | PList [TE] -- erased `Cons x (Cons y .. Nil)` (slice 3f: a list literal)
  | PCall TE [TE] -- erased `f a b`: an application Lower dispatches itself (slice 3g: closures, code calls, a local head)
  | PLam [Key] TE -- erased `\x y -> body` (Lower refuses it, as it refuses the erased lambda)

-- The plan builds plain lets, as erasure does. Where the target runs the
-- optimizer's normalization (Core.Opt.Normalize.normIn:
-- Codegen.normalizesLiterals), the erased Core handed to lowering has had
-- its lets normalized, and the plan is given the same rewrites here, rule
-- for rule, so that it stands for that Core
-- (docs/2026-12-01-TYPED-PLAN-NORMALIZATION.md); elsewhere (RV32, fuel-free
-- and ARC profiles) the lets stay, as they do in the erased Core.
--
--   * a let of an Int or string literal, or of a local, is substituted;
--   * a binding used only by the next binding's value sinks into it
--     (`let x = a in let y = b in r` to `let y = (let x = a in b) in r`);
--   * `let x = a in x` is `a`; a let whose only use is the test of the
--     conditional it encloses becomes the test; a let in a test whose
--     binder the arms do not name moves outside the conditional.
--
-- A plan key is bound once, so normIn's "nothing in the body rebinds it"
-- holds for every alias. The evaluation order is the erased one: a value
-- sinks only into the next value evaluated.
normalizePlan :: TE -> TE
normalizePlan = go M.empty
  where
    go env e = case e of
      PLet x a b -> letChain env (counts e) [] x a b
      _ -> rw (descend env e)
    descend env t = case t of
      PRef k -> M.findWithDefault t k env
      PApp h as -> PApp h (map (go env) as)
      PIf a b c -> PIf (go env a) (go env b) (go env c)
      PLet x a b -> letChain env (counts t) [] x a b
      PEqInt a i -> PEqInt (go env a) i
      PTag tid var a -> PTag tid var (go env a)
      PMk tid var fs -> PMk tid var (map (go env) fs)
      PProj i a -> PProj i (go env a)
      PStrEq a str -> PStrEq (go env a) str
      PList xs -> PList (map (go env) xs)
      PCall f as -> PCall (go env f) (map (go env) as)
      PLam ks b -> PLam ks (go (foldr M.delete env ks) b)
      _ -> t
    -- `left`: the occurrences of every key in what remains of the chain;
    -- `pend`: the bindings kept so far, innermost first
    letChain env left pend x a b =
      let a' = go env a
          here = counts a
          left1 = M.differenceWith (\l h -> Just (l - h)) left here
       in case a' of
            PInt _ -> chainOn (M.insert x a' env) left1 pend b
            PStr _ -> chainOn (M.insert x a' env) left1 pend b
            PRef y -> chainOn (M.insert x a' env) (M.insertWith (+) y (M.findWithDefault 0 x left1) left1) pend b
            _ -> let (n, pend') = absorb env left1 here pend a' in chainOn (M.delete x env) left1 ((x, n) : pend') b
    chainOn env left pend b = case b of
      PLet y c rest -> letChain env left pend y c rest
      _ -> foldl (\acc (x, a') -> rw (PLet x a' acc)) (go env b) pend
    absorb env left here pend n = case pend of
      (y, c) : more | usedHere env here y, M.findWithDefault 0 y left == 0 -> absorb env left here more (rw (PLet y c n))
      _ -> (n, pend)
    usedHere env here y = M.member y here || any (\v -> case M.lookup v env of Just (PRef y') -> y' == y; _ -> False) (M.keys here)
    counts e = M.fromListWith (+) [(k, 1 :: Int) | k <- keysInto e []]
    keysInto = planKeys
    occurs = planOccurs
    rw e = case e of
      PLet x a (PRef y) | x == y -> a
      PLet x a (PIf (PTag tid var (PRef y)) th el)
        | x == y, not (occurs x th), not (occurs x el) -> rw (PIf (PTag tid var a) th el)
      PLet x a (PIf (PRef y) th el)
        | x == y, not (occurs x th), not (occurs x el) -> rw (PIf a th el)
      PIf (PLet x a c) th el
        | not (occurs x th), not (occurs x el) -> rw (PLet x a (rw (PIf c th el)))
      _ -> e

planKeys :: TE -> [Key] -> [Key]
planKeys e acc = case e of
  PRef k -> k : acc
  PApp _ as -> foldr planKeys acc as
  PIf a b c -> planKeys a (planKeys b (planKeys c acc))
  PLet _ a b -> planKeys a (planKeys b acc)
  PEqInt a _ -> planKeys a acc
  PTag _ _ a -> planKeys a acc
  PMk _ _ fs -> foldr planKeys acc fs
  PProj _ a -> planKeys a acc
  PStrEq a _ -> planKeys a acc
  PList xs -> foldr planKeys acc xs
  PCall f as -> planKeys f (foldr planKeys acc as)
  PLam _ b -> planKeys b acc
  _ -> acc
planOccurs :: Key -> TE -> Bool
planOccurs k e = k `elem` planKeys e []

-- Which of the erased optimizer's rewrites the plan is given, so that it
-- stands for the Core that optimizer hands to lowering on this target.
data Rewrites = Rewrites
  { rewriteLets :: Bool -- Core.Opt.Normalize.normIn (Codegen.normalizesLiterals)
  , rewriteStrings :: Bool -- Core.Opt.Pipeline's string building (Codegen.reuses)
    -- the vector kernel sites emission rewrites (Codegen.kernelSites), last:
    -- given only where the function has one
  , rewriteKernels :: Maybe KernelSites
  }

-- A vector operation that calls a column kernel (Core.Opt.Vector.vecSpec):
-- given the locals in scope and an erased expression, the kernel's symbol
-- and its arguments, each one a part of the expression (or a literal).
type KernelSites = S.Set String -> Core -> Maybe (String, [Core])

allRewrites, noRewrites :: Rewrites
allRewrites = Rewrites True True Nothing
noRewrites = Rewrites False False Nothing

-- the same rewrites on one erased definition: the Core the plan stands for
rewriteErased :: Rewrites -> ([String], Core) -> ([String], Core)
rewriteErased r (ps, b) = (ps, (if rewriteStrings r then buildStringsIn else id) (if rewriteLets r then normIn (RS.fromList ps) b else b))

rewritePlan :: Rewrites -> TE -> TE
rewritePlan r = maybe id kernelPlan (rewriteKernels r) . (if rewriteStrings r then buildStringsPlan else id) . (if rewriteLets r then normalizePlan else id)

-- Codegen.kernelSites on the plan, rule for rule: a vector operation whose
-- callback has a column kernel calls the kernel (`$vkernel:SYM`, a
-- primitive of the emission) with the arguments the kernel takes, every
-- site, innermost arguments first. The decision is the emission's, made on
-- the erased form each plan node stands for; a kernel argument is the plan
-- node that stands for it.
kernelPlan :: KernelSites -> TE -> TE
kernelPlan sites = go S.empty
  where
    go bound t = case sites bound (toCore t) of
      Just (sym, args) | Just as <- mapM (argument t) args -> PApp ("$vkernel:" ++ sym) (map (go bound) as)
      _ -> descend bound t
    descend bound t = case t of
      PApp h as -> PApp h (map (go bound) as)
      PIf a b c -> PIf (go bound a) (go bound b) (go bound c)
      PLet k a b -> PLet k (go bound a) (go (S.insert (keyName k) bound) b)
      PEqInt a i -> PEqInt (go bound a) i
      PTag tid var a -> PTag tid var (go bound a)
      PMk tid var fs -> PMk tid var (map (go bound) fs)
      PProj i a -> PProj i (go bound a)
      PStrEq a str -> PStrEq (go bound a) str
      PList xs -> PList (map (go bound) xs)
      PCall f as -> PCall (go bound f) (map (go bound) as)
      PLam ks b -> PLam ks (go (foldr (S.insert . keyName) bound ks) b)
      _ -> t
    -- the node a kernel argument stands for; a literal argument (a dead
    -- capture slot) is its own
    argument t a = case [u | u <- planNodes t, toCore u == a] of
      u : _ -> Just u
      [] -> case a of
        CInt n -> Just (PInt n)
        _ -> Nothing
    planNodes t = t : case t of
      PApp _ as -> concatMap planNodes as
      PIf a b c -> concatMap planNodes [a, b, c]
      PLet _ a b -> planNodes a ++ planNodes b
      PEqInt a _ -> planNodes a
      PTag _ _ a -> planNodes a
      PMk _ _ fs -> concatMap planNodes fs
      PProj _ a -> planNodes a
      PStrEq a _ -> planNodes a
      PList xs -> concatMap planNodes xs
      PCall f as -> concatMap planNodes (f : as)
      PLam _ b -> planNodes b
      _ -> []

-- Core.Opt.Pipeline.buildStringsIn on the plan, rule for rule: an
-- interpolation or (+) chain becomes one runtime call over its pieces
-- (docs/2026-12-05-PIPELINE-STEP-2.md).
buildStringsPlan :: TE -> TE
buildStringsPlan = go
  where
    go e = case collectChain e of
      Just (ticks, leaves) ->
        let built = case foldLits (map go leaves) of
              [x] -> x
              [a, b] -> PApp "strcat" [a, b]
              xs@[_, _, _] -> PApp "$strcat3" (map unstr xs)
              xs@[_, _, _, _] -> PApp "$strcat4" (map unstr xs)
              xs -> PApp "$strcatT" [PMk (tupleTid (length xs)) 0 (map unstr xs)]
         in wrapFuel ticks built
      Nothing -> case e of
        PApp h as -> PApp h (map go as)
        PIf a b c -> PIf (go a) (go b) (go c)
        PLet k a b -> PLet k (go a) (go b)
        PEqInt a i -> PEqInt (go a) i
        PTag tid var a -> PTag tid var (go a)
        PMk tid var fs -> PMk tid var (map go fs)
        PProj i a -> PProj i (go a)
        PStrEq a str -> PStrEq (go a) str
        PList xs -> PList (map go xs)
        PCall f as -> PCall (go f) (map go as)
        PLam ks b -> PLam ks (go b)
        _ -> e
    cat t = case t of
      PApp "strcat" [a, b] -> Just (a, b)
      PCall (PGlobal "strcat") [a, b] -> Just (a, b)
      _ -> Nothing
    isFuel t = case t of PTick -> True; _ -> False
    stripFuel t = case t of
      PLet k a rest | isFuel a, not (planOccurs k rest) -> let (ts, core) = stripFuel rest in ((k, a) : ts, core)
      _ -> ([], t)
    wrapFuel ts body = foldr (\(k, a) acc -> PLet k a acc) body ts
    enough ls = length ls >= 3 || hasAdjLits ls
    collectChain e = case chainFromRhs' e of
      Just (ts, ls) | enough ls -> Just (ts, ls)
      _ -> Nothing
    -- a chain headed here: a strcat, or a single-use let that the next
    -- strcat consumes on its left
    chainFromRhs' e = case stripFuel e of
      (ts, x) | Just (a, b) <- cat x ->
        let (tsA, lsA) = chainArg a
            (tsB, lsB) = chainArg b
         in Just (ts ++ tsA ++ tsB, lsA ++ lsB)
      (ts, PLet k rhs body)
        | not (isFuel rhs),
          Just (tsR, lsR) <- chainFromRhs rhs,
          all (\(b, _) -> not (planOccurs b body)) tsR,
          Just (tsB, lsB) <- consumeLeft k body ->
            Just (ts ++ tsR ++ tsB, lsR ++ lsB)
      _ -> Nothing
    chainArg x = case chainFromRhs' x of
      Just r -> r
      Nothing -> ([], [x])
    chainFromRhs rhs = case stripFuel rhs of
      (ts, x) | Just (a, b) <- cat x ->
        let (tsA, lsA) = chainArg a
            (tsB, lsB) = chainArg b
         in Just (ts ++ tsA ++ tsB, lsA ++ lsB)
      (ts, PLet k r1 b1)
        | not (isFuel r1),
          Just (ts1, ls1) <- chainFromRhs r1,
          all (\(b, _) -> not (planOccurs b b1)) ts1,
          Just (ts2, ls2) <- consumeLeft k b1 ->
            Just (ts ++ ts1 ++ ts2, ls1 ++ ls2)
      -- a leading let of a value may move outside the combined call
      (ts, PLet k r1 b1)
        | not (isFuel r1),
          isValue r1,
          Just (ts2, ls2) <- chainFromRhs b1 ->
            Just (ts ++ ((k, go r1) : ts2), ls2)
      _ -> Nothing
    isValue t = case t of
      PRef _ -> True
      PGlobal _ -> True
      PInt _ -> True
      PStr _ -> True
      PLam _ _ -> True
      _ -> False
    consumeLeft k body = case stripFuel body of
      (ts, x) | Just (PRef v, b) <- cat x, v == k, not (planOccurs k b) ->
        let (tsB, lsB) = chainArg b in Just (ts ++ tsB, lsB)
      (ts, PLet k2 rhs2 rest2)
        | not (isFuel rhs2), not (planOccurs k rest2),
          Just (tsR, lsR) <- consumeLeft k rhs2,
          all (\(b, _) -> not (planOccurs b rest2)) tsR,
          Just (tsRest, lsRest) <- consumeLeft k2 rest2 ->
            Just (ts ++ tsR ++ tsRest, lsR ++ lsRest)
      _ -> Nothing
    foldLits (PStr a : PStr b : rest) = foldLits (PStr (a ++ b) : rest)
    foldLits (x : rest) = x : foldLits rest
    foldLits [] = []
    hasAdjLits (PStr _ : PStr _ : _) = True
    hasAdjLits (_ : rest) = hasAdjLits rest
    hasAdjLits [] = False
    unstr t = case t of
      PApp "str" [x] -> x
      PCall (PGlobal "str") [x] -> x
      _ -> t
    -- runtime/fpr.h: Tup2 4, Tup3 5, Tup4..Tup8 10..14, wider T_TUPN + n
    tupleTid n | n == 2 = 4 | n == 3 = 5 | n <= 8 = n + 6 | otherwise = tupWideBase + n

pLet :: Key -> TE -> TE -> TE
pLet k a b = case a of
  PInt _ -> substitute k a b
  _ -> PLet k a b

-- rename a plan-local key (a record pattern's projection temporary)
rekey :: Key -> Key -> TE -> TE
rekey from to = go
  where
    k' k = if k == from then to else k
    go t = case t of
      PRef k -> PRef (k' k)
      PApp h as -> PApp h (map go as)
      PIf a b c -> PIf (go a) (go b) (go c)
      PLet k a b -> PLet (k' k) (go a) (go b)
      PEqInt a i -> PEqInt (go a) i
      PTag tid var a -> PTag tid var (go a)
      PMk tid var fs -> PMk tid var (map go fs)
      PProj i a -> PProj i (go a)
      PStrEq a str -> PStrEq (go a) str
      PList xs -> PList (map go xs)
      PCall f as -> PCall (go f) (map go as)
      PLam ks b -> PLam ks (go b)
      _ -> t

-- replace a key by a literal throughout a plan
substitute :: Key -> TE -> TE -> TE
substitute k v = go
  where
    go t = case t of
      PRef k' | k' == k -> v
      PApp h as -> PApp h (map go as)
      PIf a b c -> PIf (go a) (go b) (go c)
      PLet k' a b -> pLet k' (go a) (if k' == k then b else go b)
      PEqInt a i -> PEqInt (go a) i
      PTag tid var a -> PTag tid var (go a)
      PMk tid var fs -> PMk tid var (map go fs)
      PProj i a -> PProj i (go a)
      PStrEq a str -> PStrEq (go a) str
      PList xs -> PList (map go xs)
      PCall f as -> PCall (go f) (map go as)
      PLam ks b -> PLam ks (go b)
      _ -> t

-- The shapes Codegen.Lower dispatches on, read from a plan node.
data V
  = VVar Key
  | VGlobal String
  | VInt Integer
  | VBool Bool
  | VApp String [TE]
  | VLet Key TE TE
  | VIf TE TE TE
  | VErr String
  | VTag Int Int TE
  | VEqInt TE Integer
  | VTick
  | VCore -- lowered by Codegen.Lower from the node's Core (constructors, projections)

type TEnv = M.Map Key (VId, Ty)

lowerFn :: Rewrites -> Policy -> Layout -> Prog -> M.Map String Int -> M.Map String Prim -> Function -> Either Reason Fn
-- the Core the plan stands for (parameters and body): what the erased
-- lowering would be given for the same function before any optimization
planCore :: Rewrites -> Layout -> Function -> Either Reason ([String], Core)
planCore normalizes layout f = do
  planned <- plan normalizes layout (functionName f) (functionBody f)
  pure (map (keyName . KBinder . binderId) (functionParameters f), toCore planned)

lowerFn normalizes policy layout prog ext hal f = do
  planned <- plan normalizes layout (functionName f) (functionBody f)
  lowerEntry policy M.empty prog ext hal (functionName f) (map binderName (functionParameters f)) $ \cx pvs ->
    lowerTail cx (M.fromList (zip (map (KBinder . binderId) (functionParameters f)) pvs)) planned

planRegionCore :: Rewrites -> Layout -> R.Function -> Either Reason ([String], Core)
planRegionCore normalizes layout rf = do
  planned <- planRegion normalizes layout rf
  pure (map (keyName . KBinder . R.parameterId) (R.functionParameters rf), toCore planned)

lowerRegionFn :: Rewrites -> Policy -> Layout -> Prog -> M.Map String Int -> M.Map String Prim -> R.Function -> Either Reason Fn
lowerRegionFn normalizes policy layout prog ext hal rf = do
  planned <- planRegion normalizes layout rf
  lowerEntry policy M.empty prog ext hal (R.functionLabel rf) (map R.parameterName (R.functionParameters rf)) $ \cx pvs ->
    lowerTail cx (M.fromList (zip (map (KBinder . R.parameterId) (R.functionParameters rf)) pvs)) planned

-- Plan the whole body once, before lowering, with one supply of scrutinee
-- names: the plan is pure, and erasure's fallback duplication lowers the same
-- subtree more than once.
plan :: Rewrites -> Layout -> String -> Expr -> Either Reason TE
plan normalizes layout name body = fmap (rewritePlan normalizes) (planExpr layout 0 body >>= variantPlan layout name . fst)

planRegion :: Rewrites -> Layout -> R.Function -> Either Reason TE
planRegion normalizes layout rf = fmap (rewritePlan normalizes) (planRegionBody layout rf >>= variantPlan layout (R.functionLabel rf) . fst)

-- Variant returns (Core.Typed.VariantReturns), before the let rewrites (a
-- test of the let it encloses would otherwise swallow a site's local). A
-- twin `$worker.retW.$variant.NAME` answers W words: the discriminant (a
-- Bool for a sum of two constructors, the constructor's number otherwise),
-- the constructor's fields, and zero for the words it has no field in. A
-- let of a twin's call reads them: a test of the constructor reads the
-- discriminant, a field its word. The erased Core.Opt.VariantReturns did
-- the same, rule for rule, on erased Core.
variantPlan :: Layout -> String -> TE -> Either Reason TE
variantPlan layout name body = do
  -- the sites first: a twin's result through a region exit becomes a let of
  -- the callee's words, read by field only
  read <- readVariants layout body
  case productWorkerWidth name of
    Just w | isVariantTwin name -> packVariants layout w read
    _ -> pure read

-- a call of a variant twin, as a function of the program or a code entry
variantCall :: TE -> Maybe (String, Int, [TE])
variantCall t = case t of
  PApp h args | isVariantTwin h, Just w <- productWorkerWidth h -> Just (h, w, args)
  PCall (PGlobal h) args | isVariantTwin h, Just w <- productWorkerWidth h -> Just (h, w, args)
  _ -> Nothing

-- the constructors of one type id: number -> field count
variantsOfTid :: Layout -> Int -> M.Map Int Int
variantsOfTid layout tid = M.fromList [(v, k) | c <- layoutConstructors layout, Just (t, v, k) <- [layoutConstructor layout c], t == tid]

variantDiscriminant :: M.Map Int Int -> Int -> TE
variantDiscriminant vs v
  | M.size vs == 2 = PBool (v /= fst (M.findMin vs))
  | otherwise = PInt (fromIntegral v)

variantPack :: Int -> M.Map Int Int -> Int -> [TE] -> TE
variantPack w vs v fields = PApp (packName w) (variantDiscriminant vs v : fields ++ replicate (w - 1 - length fields) (PInt 0))

-- A twin's results become its words: a constructor of the sum, written in
-- place, applied as a function, nullary or written over a cell, is packed; a
-- twin's call answers its words already; a result through a call region's
-- exit has its words copied out together (variantRegion). Anything else is
-- a twin the typed stage should not have made.
packVariants :: Layout -> Int -> TE -> Either Reason TE
packVariants layout w = go S.empty
  where
    go words e = case e of
      PLet k a b
        | Just _ <- variantCall a -> PLet k a <$> go (S.insert k words) b
        | otherwise -> PLet k a <$> go words b
      PIf c a b -> PIf c <$> go words a <*> go words b
      PErr _ -> pure e
      PRef k | S.member k words -> pure e
      PMk tid v fs | Just vs <- ofSum tid v (length fs) -> pure (variantPack w vs v fs)
      PGlobal g | Just (tid, v, 0) <- layoutConstructor layout g, Just vs <- ofSum tid v 0 -> pure (variantPack w vs v [])
      PApp g fs | Just (tid, v, k) <- layoutConstructor layout g, k == length fs, Just vs <- ofSum tid v k -> pure (variantPack w vs v fs)
      PApp "$reuse.fresh" [_, x] -> go words x
      PApp leave [PRef tok, x] | leave == hookName CallLeave -> go words x >>= variantRegion w tok (KFact (keyName tok ++ "$forward"))
      _ | Just (_, w', _) <- variantCall e, w' == w -> pure e
      _ -> Left ("typed lowering: a result of variant twin of width " ++ show w ++ " that is not of its sum")
    ofSum tid v k = let vs = variantsOfTid layout tid in
      if M.lookup v vs == Just k && not (M.null vs) && 1 + maximum (M.elems vs) == w then Just vs else Nothing

-- Core.Opt.VariantReturns.regionResult on the plan: the pending region's
-- exit runs once. A word that is a literal, or a repeat of an earlier word's
-- local, crosses the close as it is; one live word goes through the exit
-- itself; several are copied out of an active region together in a tuple.
variantRegion :: Int -> Key -> Key -> TE -> Either Reason TE
variantRegion w tok result call = do
  let leave x = PApp (hookName CallLeave) [PRef tok, x]
      saved = KFact (keyName result ++ "$saved")
      direct = PLet saved (leave (PInt 0)) (PRef result)
      static t = case t of
        PStr _ -> True
        PInt _ -> True
        PBool _ -> True
        PMk _ _ [] -> True
        _ -> False
      representatives = case call of
        PApp m fields | m == packName w, length fields == w ->
          [(i, representative i field fields) | (i, field) <- zip [0 ..] fields, not (static field)]
        _ -> [(i, i) | i <- [1 .. w - 1]]
      representative i field fields = case field of
        PRef k -> maybe i id (lookup k [(k', j) | (j, PRef k') <- zip [0 ..] (take i fields)])
        _ -> i
      live = [i | (i, j) <- representatives, i == j]
      original i = PProj i (PRef result)
      pack = PApp (packName w)
      positions = [(i, slot) | (i, j) <- representatives, Just slot <- [lookup j (zip live [0 :: Int ..])]]
      rebuild i = maybe (original i) (\slot -> PProj slot (PRef saved)) (lookup i positions)
  close <- case live of
    [] -> pure direct
    [i] -> pure (PLet saved (leave (original i)) (pack [if lookup j positions == Just 0 then PRef saved else original j | j <- [0 .. w - 1]]))
    _ -> do
      (tid, v, _) <- maybe (Left "typed lowering: no tuple layout for a variant region exit") Right (M.lookup ("Tup" ++ show (length live)) smallTupleLayouts)
      let copied = PLet saved (leave (PMk tid v (map original live))) (pack (map rebuild [0 .. w - 1]))
      pure (PIf (PApp "$callActive" [PRef tok]) copied direct)
  pure (PLet result call close)

-- The sites: a let of a twin's call, its local read only by tests of the
-- sum's constructors and by fields they make known (Core.Opt.VariantReturns
-- .reader). Under a call region the exit's words are copied out first
-- (variantRegion) and the region's token is bound in front.
readVariants :: Layout -> TE -> Either Reason TE
readVariants layout = go
  where
    go e = case e of
      PLet t rhs body | Just rewritten <- site t rhs body -> rewritten
      PLet k a b -> PLet k <$> go a <*> go b
      PApp h as -> PApp h <$> mapM go as
      PIf a b c -> PIf <$> go a <*> go b <*> go c
      PEqInt a i -> (`PEqInt` i) <$> go a
      PTag tid v a -> PTag tid v <$> go a
      PMk tid v fs -> PMk tid v <$> mapM go fs
      PProj i a -> PProj i <$> go a
      PStrEq a str -> (`PStrEq` str) <$> go a
      PList xs -> PList <$> mapM go xs
      PCall f as -> PCall <$> go f <*> mapM go as
      PLam ks b -> PLam ks <$> go b
      _ -> pure e
    site t rhs body = case rhs of
      PLet x a rest | not (planOccurs x body), Just inner <- site t rest body -> Just (PLet x <$> go a <*> inner)
      PApp leave [PRef tok, call] | leave == hookName CallLeave, Just (_, w, _) <- variantCall call -> Just $ do
        call' <- go call
        let packet = KFact (keyName t ++ "$packet")
        body' <- reading w t body
        exit <- variantRegion w tok packet call'
        PLet t exit <$> go body'
      _ | Just (_, w, _) <- variantCall rhs -> Just $ do
        rhs' <- go rhs
        body' <- reading w t body
        PLet t rhs' <$> go body'
      _ -> Nothing
    -- a local the body does not read is left as it is: its words are bound
    -- and not read
    reading w t body
      | not (planOccurs t body) = pure body
      | otherwise = case firstTag t body of
          Nothing -> Left "typed lowering: a variant site read without a test of its constructor"
          Just tid -> do
            let vs = variantsOfTid layout tid
            when (M.null vs || 1 + maximum (M.elems vs) /= w) (Left "typed lowering: a variant site whose sum does not fit its twin")
            maybe (Left "typed lowering: a variant site read other than by its constructor's tests and fields") Right (variantReader vs tid t body)
    firstTag t e = case e of
      PTag tid _ (PRef x) | x == t -> Just tid
      PLet a (PRef x) b | x == t -> firstTag t (rekey a t b)
      _ -> foldr (\c acc -> maybe acc Just (firstTag t c)) Nothing (planChildren e)

planChildren :: TE -> [TE]
planChildren e = case e of
  PApp _ as -> as
  PIf a b c -> [a, b, c]
  PLet _ a b -> [a, b]
  PEqInt a _ -> [a]
  PTag _ _ a -> [a]
  PMk _ _ fs -> fs
  PProj _ a -> [a]
  PStrEq a _ -> [a]
  PList xs -> xs
  PCall f as -> f : as
  PLam _ b -> [b]
  _ -> []

-- The words read in place of the value: tests of the constructor read the
-- discriminant, decided where an enclosing test already decided it; a field
-- reads the word after the discriminant, only where every constructor still
-- possible has it. Another name for the local is the local.
variantReader :: M.Map Int Int -> Int -> Key -> TE -> Maybe TE
variantReader variants tid t = go variants
  where
    tag = PProj 0 (PRef t)
    test v
      | M.size variants == 2 = PTag 1 (if v == fst (M.findMin variants) then 0 else 1) tag
      | otherwise = PEqInt tag (fromIntegral v)
    go possible e = case e of
      PRef x | x == t -> Nothing
      PIf (PTag tid' v (PRef x)) a b | x == t -> do
        guard (tid' == tid)
        case M.lookup v possible of
          Nothing -> go possible b
          Just k
            | M.size possible == 1 -> go possible a
            | otherwise -> PIf (test v) <$> go (M.singleton v k) a <*> go (M.delete v possible) b
      PTag tid' v (PRef x) | x == t -> do
        guard (tid' == tid)
        pure $ if M.notMember v possible then PBool False else if M.size possible == 1 then PBool True else test v
      PProj i (PRef x) | x == t -> do
        guard (i >= 0 && all (> i) possible)
        pure (PProj (i + 1) (PRef t))
      PLet a (PRef x) b | x == t -> go possible (rekey a t b)
      PLam ks b | planOccurs t b -> Nothing
                | otherwise -> pure (PLam ks b)
      PApp h as -> PApp h <$> mapM (go possible) as
      PIf a b c -> PIf <$> go possible a <*> go possible b <*> go possible c
      PLet k a b -> PLet k <$> go possible a <*> go possible b
      PEqInt a i -> (`PEqInt` i) <$> go possible a
      PTag tid' v a -> PTag tid' v <$> go possible a
      PMk tid' v fs -> PMk tid' v <$> mapM (go possible) fs
      PProj i a -> PProj i <$> go possible a
      PStrEq a str -> (`PStrEq` str) <$> go possible a
      PList xs -> PList <$> mapM (go possible) xs
      PCall f as -> PCall <$> go possible f <*> mapM (go possible) as
      _ -> pure e

planRegionBody :: Layout -> R.Function -> Either Reason (TE, Int)
planRegionBody layout rf = case R.functionBody rf of
  R.Original -> planExpr layout 0 (functionBody (R.functionSource rf))
  R.Ordinary e -> planExpr layout 0 e
  R.LoopEntry eager inner ps mark seqn ->
    let kSeq = KBinder (R.controlId seqn)
        kMark = KBinder (R.controlId mark)
        seqExpr = marked (R.mutationBits inner Nothing) $
                  if eager then PApp (hookName Open) [PApp (hookName SequenceNumber) [PInt 0]]
                  else PApp (hookName SequenceNumber) [PInt 0]
     in pure (PLet kSeq seqExpr
          (PLet kMark (PApp (hookName PoolMark) [PInt 0])
            (PApp (hookName LoopLeave) [PRef kSeq, PApp inner (map (PRef . KBinder . binderId) ps ++ [PRef kMark, PRef kSeq])])), 0)
  R.LoopInner boundary ps mark seqn flow -> do
    let kMark = KBinder (R.controlId mark)
        kSeq = KBinder (R.controlId seqn)
    (inner, n1) <- planFlow layout False (Just (kMark, kSeq)) 0 flow
    pure $ case boundary of
      Nothing -> (inner, n1)
      Just gate ->
        let cold = PApp (R.boundaryLabel gate) (map (PRef . KBinder . binderId) ps ++ [PRef kMark, PRef kSeq])
            ready = case gate of
              R.AllocationBoundary _ -> inner
              R.ReceiveBoundary _ probe -> PIf (receiveReadyTE probe ps) inner cold
         in (PIf (PApp (hookName HasRoom) [PRef kMark]) ready cold, n1)
  R.LoopCycle inner ps changing _ seqn ->
    let kPacked = KScrut 0
        kMark2 = KScrut 1
        kSeq = KBinder (R.controlId seqn)
        slot i = case lookup i (zip changing [0 :: Int ..]) of
          Nothing -> PRef (KBinder (binderId (ps !! i)))
          Just k -> if length changing == 1 then PRef kPacked else PProj k (PRef kPacked)
        -- a loop that writes its state in place says so, and which component
        seqNow = marked (R.mutationBits inner (Just changing)) (PRef kSeq)
     in pure (PLet kPacked (PApp (hookName Cycle) [seqNow, packStateTE [PRef (KBinder (binderId (ps !! i))) | i <- changing]])
          (PLet kMark2 (PApp (hookName PoolMark) [PInt 0])
            (PApp inner ([slot i | i <- [0 .. length ps - 1]] ++ [PRef kMark2, seqNow]))), 2)
  R.ReceiveEntry helper ps live ->
    pure (PApp (hookName ReceiveLoop)
      [PCall (PGlobal helper) [packStateTE [PRef (KBinder (binderId (ps !! i))) | i <- live]], PInt (fromIntegral (length live))], 0)
  R.ReceiveThunk state _ slots flow -> do
    (result, n1) <- planFlow layout True Nothing 0 flow
    let count = length [() | R.LiveSlot {} <- slots]
        kState = KBinder (R.controlId state)
        one slot rest = case slot of
          R.DeadSlot b -> PLet (KBinder (binderId b)) (PInt 0) rest
          R.LiveSlot b i -> PLet (KBinder (binderId b)) (if count == 1 then PRef kState else PProj i (PRef kState)) rest
    pure (foldr one result slots, n1)
  R.ReceiveLocal flow -> planFlow layout True Nothing 0 flow

-- the sequence number of a region whose loop writes its state in place
marked :: Maybe Integer -> TE -> TE
marked bits seqValue = maybe seqValue (\k -> PApp "bor" [seqValue, PInt k]) bits

packStateTE :: [TE] -> TE
packStateTE [] = PInt 0
packStateTE [x] = x
packStateTE xs = PMk (case length xs of 2 -> 4; 3 -> 5; k | k <= 8 -> k + 6; k -> tupWideBase + k) 0 xs

receiveReadyTE :: R.ReceiveProbe -> [Binder] -> TE
receiveReadyTE probe ps = PApp (hookName ReceiveReady) [PInt mode, peer]
  where
    (mode, peer) = case probe of
      R.UnknownReceive -> (0, PInt 0)
      R.AnyMessage -> (1, PInt 0)
      R.SenderMessage i -> (2, PRef (KBinder (binderId (ps !! i))))
      R.SenderMessageOrDead i -> (3, PRef (KBinder (binderId (ps !! i))))
      R.ResultMessage -> (4, PInt 0)
      R.NonBlocking -> (5, PInt 0)

finishTE :: Bool -> TE -> TE
finishTE False e = e
finishTE True (PLet k a b) = PLet k a (finishTE True b)
finishTE True (PIf c a b) = PIf c (finishTE True a) (finishTE True b)
finishTE True e = PMk 4 0 [PBool False, e]

planFlow :: Layout -> Bool -> Maybe (Key, Key) -> Int -> R.Flow -> Either Reason (TE, Int)
planFlow layout receiving controls n flow = case flow of
  R.Value e -> do
    (e', n1) <- planExpr layout n e
    pure (finishTE receiving e', n1)
  R.Bind b rhs body -> do
    (rhs', n1) <- planExpr layout n rhs
    (body', n2) <- planFlow layout receiving controls n1 body
    pure (PLet (KBinder (binderId b)) rhs' body', n2)
  R.BindPattern p rhs body ->
    planBindPattern layout n p rhs (\k -> planFlow layout receiving controls k body)
      (finishTE receiving (PErr ("let pattern: no match; pattern was " ++ patDisplay p)))
  R.Then a b -> do
    (a', n1) <- planExpr layout (n + 1) a
    (b', n2) <- planFlow layout receiving controls n1 b
    pure (PLet (KScrut n) a' b', n2)
  R.Branch c a b -> do
    (c', n1) <- planExpr layout n c
    (a', n2) <- planFlow layout receiving controls n1 a
    (b', n3) <- planFlow layout receiving controls n2 b
    pure (PIf c' a' b', n3)
  R.Note body -> planFlow layout receiving controls n body
  R.Match style args alternatives fallback -> do
    (xs, n1) <- planExprList layout n args
    (next, n2) <- planFlow layout receiving controls n1 fallback
    let alts = [(ps, gs, body) | R.Alternative ps gs body <- alternatives]
        emitBody = planFlow layout receiving controls
    case (style, xs) of
      (CaseMatch, [scrut]) -> planCaseArmsWith layout emitBody n2 False next scrut alts
      (FunctionMatch _, _) -> planFunctionArmsWith layout emitBody n2 False next xs alts
      _ -> Left "typed lowering: a malformed region match arity"
  R.Tail call -> do
    (args, n1) <- planExprList layout n (R.callArguments call)
    let route = R.callRoute call
    if not receiving then case controls of
      Just (kMark, kSeq) -> pure (PApp (R.routeLabel route) (args ++ [PRef kMark, PRef kSeq]), n1)
      Nothing -> Left "typed lowering: absent loop control cells"
    else do
      let saved = [KScrut (n1 + i) | i <- [0 .. length args - 1]]
          state = packStateTE [PRef (saved !! i) | i <- R.routeLive route]
          next = if R.routeBoundary route
            then PMk 4 0 [PBool True, PCall (PGlobal (R.routeLabel route)) [state]]
            else PApp (R.routeLabel route) (map PRef saved)
      pure (foldr (\(k, v) rest -> PLet k v rest) next (zip saved args), n1 + length args)

planExpr :: Layout -> Int -> Expr -> Either Reason (TE, Int)
planExpr layout = go
  where
    go :: Int -> Expr -> Either Reason (TE, Int)
    go n e = case exprNode e of
      Note x -> go n x
      Var (T.Local uid) -> pure (PRef (KBinder uid), n)
      Var (Global name _) -> pure (PGlobal name, n)
      IntValue i -> pure (PInt i, n)
      BoolValue b -> pure (PBool b, n)
      BoolTest b x -> do (x', n1) <- go n x; pure (PTag 1 (if b then 1 else 0) x', n1)
      EntryTick -> pure (PTick, n)
      Fail m -> pure (PErr m, n)
      -- products (slice 3d), as erasure builds them
      Construct name xs -> do
        (tid, var, ar) <- constructor name
        when (ar /= length xs) (Left "typed lowering: a constructor value layout arity")
        (xs', n1) <- goList n xs
        let raw = layoutI64 layout name
        pure (PMk tid var [if i `elem` raw then PApp "I64.toField" [x] else x | (i, x) <- zip [0 :: Int ..] xs'], n1)
      TupleValue xs -> do
        (tid, var, _) <- constructor ("Tup" ++ show (length xs))
        (xs', n1) <- goList n xs
        pure (PMk tid var xs', n1)
      -- a string literal (slice 3e)
      StringValue str -> pure (PStr str, n)
      LayoutLiteral spec -> pure (PStr spec, n)
      VectorBuild builder evidence -> do
        (value, n1) <- go n evidence
        pure (PApp (builderRuntimeName builder) [value], n1)
      -- lists (slice 3f), as erasure builds them: a literal is its Cons
      -- chain, a builder is its body (the stores are SetField)
      ListValue xs -> do
        (xs', n1) <- goList n xs
        pure (PList xs', n1)
      ListBuilder _ _ body -> go n body
      -- records (slice 3d-ii), as erasure builds them
      RecordValue fs -> do
        let sorted = sortOn fst fs
        tid <- shape (map fst sorted)
        (vs, n1) <- goList n (map snd sorted)
        pure (PMk tid (length sorted) vs, n1)
      RecordField base path -> do
        (x, n1) <- go n base
        (value, _, n2) <- foldM (\(v, ty, k) name -> do
            (f, k') <- project ty v name k
            pure (f, ty >>= (\t -> fieldType t [name]), k')) (x, Just (exprType base), n1) path
        pure (value, n2)
      RecordUpdate base fields -> do
        (x, n1) <- go n base
        let k = KScrut n1
        (body, n2) <- update (PRef k) fields (n1 + 1)
        pure (PLet k x body, n2)
      PlannedUpdate base updatePlan -> do
        (x, n1) <- go n base
        let k = KScrut n1
        (body, n2) <- plannedUpdate (Just (exprType base)) (PRef k) updatePlan (n1 + 1)
        pure (PLet k x body, n2)
      -- a pattern binding (slice 3d-iii): the value bound to a temporary,
      -- then the pattern matched against it (erasure's bindPattern)
      LetPattern p rhs body ->
        bindPattern n p rhs (\k -> go k body)
          (PErr ("let pattern: no match; pattern was " ++ patDisplay p))
      -- the TRMC tail store: a primitive call
      SetField base 1 value -> do
        (b, n1) <- go n base
        (v, n2) <- go n1 value
        pure (PApp "$trmc.setTail" [b, v], n2)
      -- a product built over a local's cell, as erasure marks it
      ReuseCell root x -> do
        (x', n1) <- go n x
        let over c = case c of
              PLet k a b -> PLet k a <$> over b
              PIf t a b -> PIf t <$> over a <*> over b
              PErr _ -> pure c
              PMk _ _ (_ : _) -> pure (PApp "$reuse.fresh" [PRef (KBinder root), c])
              _ -> Left "typed lowering: reuse of a value that is not written in place"
        built <- over x'
        pure (built, n1)
      -- a local pack, as erasure marks it: each product of the tree is its
      -- fields in registers (lowerBind gives the tree one join)
      LocalPack x -> do
        (x', n1) <- go n x
        let over c = case c of
              PLet k a b -> PLet k a <$> over b
              PIf t a b -> PIf t <$> over a <*> over b
              PErr _ -> pure c
              PMk _ _ fs | length fs >= 2, length fs <= 8 -> pure (PApp (packName (length fs)) fs)
              _ -> Left "typed lowering: a local pack that does not end in products"
        packed <- over x'
        pure (packed, n1)
      Let p a b -> do
        (a', n1) <- go n a
        (b', n2) <- go n1 b
        pure (PLet (KBinder (binderId p)) a' b', n2)
      If a b c -> do
        (a', n1) <- go n a
        (b', n2) <- go n1 b
        (c', n3) <- go n2 c
        pure (PIf a' b' c', n3)
      Apply _ _ -> case spine e [] of
        (h, args) -> case exprNode h of
          Var (Global name _) -> do
            (args', n1) <- goList n args
            -- as erasure names it: a store says what its vector's element is
            let named = case args of
                  [_, _, handle] -> Read.storeNameAs (Read.elementOf (exprType handle)) name
                  _ -> name
            pure (PApp named args', n1)
          -- any other head (a local, a closure, a code call's result):
          -- erasure's curried application, dispatched by Lower
          _ -> do
            (h', n1) <- go n h
            (args', n2) <- goList n1 args
            pure (PCall h' args', n2)
      -- closures (slice 3g), as erasure builds them: the code label applied
      -- to its captures (and, for a code call, its arguments)
      ClosureValue (CodeId label) captures ->
        pure (PCall (PGlobal label) (map (PRef . KBinder) captures), n)
      CodeCall (CodeId label) captures args -> do
        (args', n1) <- goList n args
        pure (PCall (PGlobal label) (map (PRef . KBinder) captures ++ args'), n1)
      Lambda ps b -> do
        (b', n1) <- go n b
        pure (PLam (map (KBinder . binderId) ps) b', n1)
      -- a result pipe: erasure's scrutinee let and Ok test
      ResultPipe a fn -> do
        let ks = KScrut n; kok = KScrut (n + 1); kerr = KScrut (n + 2)
        (x, n1) <- go (n + 3) a
        (f', n2) <- go n1 fn
        (tid, var, _) <- constructor "Ok"
        let success = PLet kok (PProj 0 (PRef ks)) (PCall f' [PRef kok])
            failure = PLet kerr (PProj 0 (PRef ks)) (PCall (PGlobal "Err") [PRef kerr])
        pure (PLet ks x (PIf (PTag tid var (PRef ks)) success failure), n2)
      -- a sequence: erasure binds the first value to a fresh `seq` name
      Sequence a b -> do
        (a', n1) <- go (n + 1) a
        (b', n2) <- go n1 b
        pure (PLet (KScrut n) a' b', n2)
      -- a join call: erasure calls the join's code by its label, captures
      -- first (a known function of the program)
      JoinCall (CodeId label) captures args -> do
        (args', n1) <- goList n args
        pure (PApp label (map (PRef . KBinder) captures ++ args'), n1)
      -- a call region (placement's typed result): erasure's token binding
      -- around the call (Core.Typed.Erase); the two operations are lowered
      -- as foreign calls (regionHooks)
      CallRegion x -> do
        (x', n1) <- go (n + 1) x
        let k = KScrut n
        pure (PLet k (PApp (hookName CallPending) [PInt 0]) (PApp (hookName CallLeave) [PRef k, x']), n1)
      Match CaseMatch [arg] alts -> do
        (arg', n1) <- go n arg
        let k = KScrut n1
            message = "case: no matching pattern; arms were [" ++ intercalate "," [patDisplay p | Alternative [p] _ _ <- alts] ++ "]"
        (arms, n2) <- planCaseArmsWith layout go (n1 + 1) True (PErr message) (PRef k) (map arm alts)
        pure (PLet k arg' arms, n2)
      Match (FunctionMatch owner) args alts -> do
        (args', n1) <- goList n args
        planFunctionArmsWith layout go n1 True (PErr ("no matching clause for " ++ owner)) args' (map arm alts)
      MatchTail CaseMatch [arg] alts fallback -> do
        (arg', n1) <- go n arg
        (fb, n2) <- go n1 fallback
        planCaseArmsWith layout go n2 False fb arg' (map arm alts)
      MatchTail (FunctionMatch _) args alts fallback -> do
        (args', n1) <- goList n args
        (fb, n2) <- go n1 fallback
        planFunctionArmsWith layout go n2 False fb args' (map arm alts)
      Match {} -> Left "typed lowering: a malformed case arity"
      MatchTail {} -> Left "typed lowering: a malformed match tail"
      other -> Left ("typed lowering: the form " ++ formName other)
    arm (Alternative ps gs b) = (ps, gs, b)
    shape fs = maybe (Left ("typed lowering: unknown record " ++ show fs)) Right (M.lookup (sort fs) (layoutRecords layout))
    project = planProject layout
    bindPattern = planBindPattern layout
    constructor = planConstructor layout
    goList = planExprList layout
    update scrut assigns n0 = do
      let roots = nub [r | (r : _, _) <- assigns]
          cands = [(fs, tid) | (fs, tid) <- M.toList (layoutRecords layout), all (`elem` fs) roots]
      when (null cands) (Left ("typed lowering: no record shape has fields " ++ show roots))
      (arms, n1) <- foldM (\(acc, n) (fs, tid) -> do
          (vals, n') <- foldM (\(vs, k) (idx, name) ->
              case [(path, e) | (path@(r : _), e) <- assigns, r == name] of
                [] -> pure (vs ++ [PProj idx scrut], k)
                [([_], e)] -> do (v, k') <- go k e; pure (vs ++ [v], k')
                deeper -> do (v, k') <- update (PProj idx scrut) [(drop 1 path, e) | (path, e) <- deeper] k; pure (vs ++ [v], k'))
            ([], n) (zip [0 ..] (sort fs))
          pure (acc ++ [(tid, length fs, PMk tid (length fs) vals)], n')) ([], n0) cands
      pure $ case arms of
        [(_, _, b)] -> (b, n1)
        _ -> (foldr (\(tid, ar, b) rest -> PIf (PTag tid ar scrut) b rest) (PErr "record update: no shape matched") arms, n1)
    plannedUpdate recordType scrut (UpdatePlan roots branches) n0 = do
      let expected = [(tid, fs) | (fs, tid) <- recordShapes (layoutRecords layout) recordType roots]
          catalog = [(tid, fs) | (fs, tid) <- recordShapes (layoutRecords layout) Nothing roots]
          actual = [(tid, map fst fields) | UpdateBranch tid fields <- branches]
      when (null expected || not (all (`elem` actual) expected) || not (all (`elem` catalog) actual))
        (Left "typed lowering: a stale record update plan")
      (arms, n1) <- foldM (\(acc, n) (UpdateBranch tid fields) -> do
          (vals, n') <- foldM (\(vs, k) (idx, (name, value)) -> case value of
              KeepField -> pure (vs ++ [PProj idx scrut], k)
              ReplaceField x -> do (v, k') <- go k x; pure (vs ++ [v], k')
              NestedUpdate tree -> do
                (v, k') <- plannedUpdate (recordType >>= (\t -> fieldType t [name])) (PProj idx scrut) tree k
                pure (vs ++ [v], k'))
            ([], n) (zip [0 :: Int ..] fields)
          pure (acc ++ [(tid, length fields, PMk tid (length fields) vals)], n'))
        ([], n0) [b | b@(UpdateBranch tid fields) <- branches, (tid, map fst fields) `elem` expected]
      pure $ case arms of
        [(_, _, b)] | closedRowShape recordType -> (b, n1)
        _ -> (foldr (\(tid, ar, b) rest -> PIf (PTag tid ar scrut) b rest) (PErr "record update: no shape matched") arms, n1)
    spine x acc = case exprNode x of
      Apply f a -> spine f (a : acc)
      Note y -> spine y acc
      _ -> (x, acc)

planExprList :: Layout -> Int -> [Expr] -> Either Reason ([TE], Int)
planExprList _ n [] = pure ([], n)
planExprList layout n (x : xs) = do
  (x', n1) <- planExpr layout n x
  (xs', n2) <- planExprList layout n1 xs
  pure (x' : xs', n2)

-- erasure's projection: one shape with a closed row projects; several
-- dispatch on the variant
planProject :: Layout -> Maybe Type -> TE -> String -> Int -> Either Reason (TE, Int)
planProject layout recordType scrut name n = do
  let cands = [(tid, length (takeWhile (/= name) (sort fs)), length fs)
              | (fs, tid) <- recordShapes (layoutRecords layout) recordType [name]]
  pure $ case cands of
    [] -> (PErr ("no record shape has field ." ++ name), n)
    [(_, idx, _)] | closedRowShape recordType -> (PProj idx scrut, n)
    many ->
      let k = KScrut n
       in (PLet k scrut (foldr (\(tid, idx, ar) rest -> PIf (PTag tid ar (PRef k)) (PProj idx (PRef k)) rest)
              (PErr ("no shape with field ." ++ name ++ " matched")) many), n + 1)

planCaseArmsWith :: Layout -> (Int -> a -> Either Reason (TE, Int)) -> Int -> Bool -> TE -> TE -> [([Pattern], [Guard], a)] -> Either Reason (TE, Int)
planCaseArmsWith layout emitBody n0 makeJoins fallback scrut alts = loop n0 True alts
  where
    loop n _ [] = pure (fallback, n)
    loop n first (([p], gs, body) : rest) = do
      (next, n1) <- loop n False rest
      when (makeJoins && not (planTrivial next) && planTests p + length gs > 1)
        (Left "typed lowering: a case fallback join (erasure builds a lambda)")
      (body', n2) <- emitBody n1 body
      (inner, n3) <- planGuards layout n2 gs body' next
      certain <- if null rest && not first && all (\(_, g, _) -> null g) alts
        then coveredHead p else pure False
      matched <- if certain then case patNode p of
          ConstructorPattern name ps -> planMatchFieldsRaw layout (layoutI64 layout name) scrut ps inner next
          TuplePattern ps -> planMatchFieldsRaw layout [] scrut ps inner next
          _ -> planMatchPat layout scrut p inner next
        else planMatchPat layout scrut p inner next
      pure (matched, n3)
    loop _ _ _ = Left "typed lowering: a case pattern arity"
    coveredHead p = case patNode p of
      ConstructorPattern name _ -> do
        (tid, _, _) <- planConstructor layout name
        let earlier = [c | ([q], _, _) <- init alts, ConstructorPattern c ps <- [patNode q], all planIrrefutable ps]
            siblings = [c | c <- layoutConstructors layout, Just (t, _, _) <- [layoutConstructor layout c], t == tid, c /= name]
        pure (all (`elem` earlier) siblings)
      _ -> pure False

planFunctionArmsWith :: Layout -> (Int -> a -> Either Reason (TE, Int)) -> Int -> Bool -> TE -> [TE] -> [([Pattern], [Guard], a)] -> Either Reason (TE, Int)
planFunctionArmsWith layout emitBody n0 makeJoins bottom args alts = loop n0 alts
  where
    loop n [] = pure (bottom, n)
    loop n ((ps, gs, body) : rest) = do
      (next, n1) <- loop n rest
      when (makeJoins && sum (map planTests ps) + length gs > 1 && not (planTrivial next))
        (Left "typed lowering: a function clause join")
      when (length ps /= length args) (Left "typed lowering: a function clause arity")
      (body', n2) <- emitBody n1 body
      (inner, n3) <- planGuards layout n2 gs body' next
      matched <- foldr (\(x, p) k -> k >>= \b -> planMatchPat layout x p b next) (pure inner) (zip args ps)
      pure (matched, n3)

planGuards :: Layout -> Int -> [Guard] -> TE -> TE -> Either Reason (TE, Int)
planGuards _ n [] ok _ = pure (ok, n)
planGuards layout n (g : rest) ok fallback = case g of
  BoolGuard e -> do
    (e', n1) <- planExpr layout n e
    (inner, n2) <- planGuards layout n1 rest ok fallback
    pure (PIf e' inner fallback, n2)
  -- a pattern guard (slice 3d-iii): the value bound to a temporary and
  -- matched, the remaining guards inside
  PatternGuard p e -> planBindPattern layout n p e (\k -> planGuards layout k rest ok fallback) fallback

-- Pair-free reads snapshot the old handle before matching either binder.
-- Keep the read/check even when its element is discarded.
planBindPattern :: Layout -> Int -> Pattern -> Expr -> (Int -> Either Reason (TE, Int)) -> TE -> Either Reason (TE, Int)
planBindPattern layout n p rhs continuation failure = case (exprNode rhs, patNode p) of
  (VectorReadPair op indices handle, TuplePattern [valuePat, handlePat]) -> do
    when (length indices /= Read.indexArity op)
      (Left "typed lowering: vector read index arity")
    (args, n1) <- planExprList layout n indices
    (original, n2) <- planExpr layout n1 handle
    let saved = KScrut n2
        value = KScrut (n2 + 1)
    (next, n3) <- continuation (n2 + 2)
    afterHandle <- planMatchPat layout (PRef saved) handlePat next failure
    matched <- planMatchPat layout (PRef value) valuePat afterHandle failure
    pure (PLet saved original (PLet value
      (PApp (Read.peekNameAs (Read.elementOf (exprType handle)) op) (args ++ [PRef saved])) matched), n3)
  _ -> do
    (v, n1) <- planExpr layout n rhs
    let k = KScrut n1
    (next, n2) <- continuation (n1 + 1)
    matched <- planMatchPat layout (PRef k) p next failure
    pure (PLet k v matched, n2)

planMatchPat :: Layout -> TE -> Pattern -> TE -> TE -> Either Reason TE
planMatchPat layout scrut p ok failed = case patNode p of
  Wildcard -> pure ok
  Bind b -> pure (PLet (KBinder (binderId b)) scrut ok)
  IntegerPattern i -> pure (PIf (PEqInt scrut i) ok failed)
  StringPattern str -> pure (PIf (PStrEq scrut str) ok failed)
  ConstructorPattern name ps -> do
    (tid, variant, ar) <- planConstructor layout name
    when (ar /= length ps) (Left "typed lowering: a constructor pattern layout arity")
    inner <- planMatchFieldsRaw layout (layoutI64 layout name) scrut ps ok failed
    pure (PIf (PTag tid variant scrut) inner failed)
  TuplePattern ps -> do
    (tid, variant, _) <- planConstructor layout ("Tup" ++ show (length ps))
    inner <- planMatchFieldsRaw layout [] scrut ps ok failed
    pure (PIf (PTag tid variant scrut) inner failed)
  -- each field projected and bound; a dispatching projection's
  -- temporary is keyed by the field's binder
  RecordPattern fs -> foldr (\(name, b) rest -> do
      k <- rest
      -- KScrut (-1): a placeholder no counter produces
      x <- either Left (Right . fst) (planProject layout (Just (patType p)) scrut name (-1))
      pure (PLet (KBinder (binderId b)) (rekey (KScrut (-1)) (KField (binderId b)) x) k)) (pure ok) fs

-- C6 stage 3c: erasure's I64 fields, bound through a fresh box
planMatchFieldsRaw :: Layout -> [Int] -> TE -> [Pattern] -> TE -> TE -> Either Reason TE
planMatchFieldsRaw layout raw scrut ps ok failed =
  foldr (\(i, q) rest -> rest >>= \k ->
      planMatchPat layout (if i `elem` raw then PApp "I64.ofField" [PProj i scrut] else PProj i scrut) q k failed)
    (pure ok) (zip [0 ..] ps)

planConstructor :: Layout -> String -> Either Reason (Int, Int, Int)
planConstructor layout name = maybe (Left ("typed lowering: unknown constructor " ++ name)) Right (layoutConstructor layout name)

planTests :: Pattern -> Int
planTests p = case patNode p of
  IntegerPattern _ -> 1
  StringPattern _ -> 1
  ConstructorPattern _ ps -> 1 + sum (map planTests ps)
  TuplePattern ps -> 1 + sum (map planTests ps)
  _ -> 0

planIrrefutable :: Pattern -> Bool
planIrrefutable p = case patNode p of Bind _ -> True; Wildcard -> True; RecordPattern _ -> True; _ -> False

-- erasure's `trivial`: the fallback erases to CErr
planTrivial :: TE -> Bool
planTrivial = \case
  PErr _ -> True
  _ -> False

-- Read a plan node as the Core shape Codegen.Lower dispatches on.
view :: TE -> V
view = \case
  PRef k -> VVar k
  PGlobal n -> VGlobal n
  PInt n -> VInt n
  PBool b -> VBool b
  PApp h args -> VApp h args
  PTick -> VTick
  PIf c a b -> VIf c a b
  PLet k a b -> VLet k a b
  PErr m -> VErr m
  PEqInt s n -> VEqInt s n
  PTag t v s -> VTag t v s
  PMk {} -> VCore
  PProj {} -> VCore
  PStr _ -> VCore
  PStrEq {} -> VCore
  PList _ -> VCore
  PCall {} -> VCore
  PLam {} -> VCore

formName :: Node -> String
formName = \case
  StringValue _ -> "string literal"
  Lambda _ _ -> "lambda"
  LetRec {} -> "recursive let"
  Construct {} -> "constructor"
  TupleValue _ -> "tuple"
  ListValue _ -> "list literal"
  RecordValue _ -> "record"
  RecordField {} -> "record field"
  RecordUpdate {} -> "record update"
  PlannedUpdate {} -> "planned record update"
  ResultPipe {} -> "result pipe"
  Sequence {} -> "sequence"
  LetPattern {} -> "pattern binding"
  ClosureValue {} -> "closure"
  CodeCall {} -> "code call"
  JoinCall {} -> "join call"
  LayoutLiteral _ -> "layout literal"
  VectorBuild {} -> "vector build"
  VectorReadPair {} -> "vector read"
  CallRegion _ -> "call region"
  ListBuilder {} -> "list builder"
  SetField {} -> "field store"
  ReuseCell {} -> "cell reuse"
  LocalPack {} -> "local pack"
  _ -> "node"

-- A primitive application other than the integer operators (slice 3c) is
-- lowered by Codegen.Lower's own dispatch, so the two cannot drift. Lower
-- interleaves argument evaluation with its coercions (it untags a local
-- before it evaluates the next argument), so it is given the application
-- whole, as the Core the plan mirrors (each plan node is the erased form it
-- stands for), with the plan's bound values under their own names.
delegate :: Cx -> TEnv -> String -> [TE] -> L (Lower.Env, Core)
delegate _ env h args = pure (coreEnv env, foldl CApp (CVar h) (map toCore args))

-- the plan's bound values under their Core names
coreEnv :: TEnv -> Lower.Env
coreEnv env = M.fromList [(keyName k, r) | (k, r) <- M.toList env]

keyName :: Key -> String
keyName k = case k of
  KBinder (BinderId (Namespace ns) i) -> "%typed.binder." ++ ns ++ "." ++ show i
  KScrut n -> "%typed.scrut." ++ show n
  KField (BinderId (Namespace ns) i) -> "%typed.field." ++ ns ++ "." ++ show i
  KFact s -> s

-- the erased form a plan node stands for
toCore :: TE -> Core
toCore t = case t of
  PRef k -> CVar (keyName k)
  PGlobal g -> CVar g
  PInt i -> CInt i
  PBool b -> CMk 1 (if b then 1 else 0) []
  PApp h as -> foldl CApp (CVar h) (map toCore as)
  PTick -> CApp (CVar entryTickName) (CInt 0)
  PIf a b c -> CIf (toCore a) (toCore b) (toCore c)
  PLet k a b -> CLet (keyName k) (toCore a) (toCore b)
  PErr m -> CErr m
  PEqInt a i -> CApp (CApp (CVar "==") (toCore a)) (CInt i)
  PTag tid var a -> CTagEq tid var (toCore a)
  PMk tid var fs -> CMk tid var (map toCore fs)
  PProj i a -> CProj i (toCore a)
  PStr str -> CStr str
  PStrEq a str -> CApp (CApp (CVar "==") (toCore a)) (CStr str)
  PCall f as -> foldl CApp (toCore f) (map toCore as)
  PLam ks b -> CLam (map keyName ks) (toCore b)
  PList xs -> foldr (\x rest -> CApp (CApp (CVar "Cons") (toCore x)) rest) (CVar "Nil") xs

-- Each function below follows its namesake in Codegen.Lower for the S1 shapes.

lowerTail :: Cx -> TEnv -> TE -> L ()
lowerTail cx env expr = ended (go expr) >> pure ()
  where
    go te
      -- a twin's words: a pack, or a local that holds them
      | TProduct _ <- cxResult cx, inWords te = Lower.lowerTail cx (coreEnv env) (toCore te)
    go te = case view te of
      VCore -> Lower.lowerTail cx (coreEnv env) (toCore te)
      VLet k a b -> lowerBind cx env k a >>= \env' -> lowerTail cx env' b
      VIf c t f -> do
        p <- lowerCond cx env c
        (bt, _) <- newBlock []
        (bf, _) <- newBlock []
        close (TCondBr p bt [] bf [])
        open bt [] >> lowerTail cx env t
        open bf [] >> lowerTail cx env f
      VErr msg -> close (TUnreachable msg)
      VGlobal h | polProfile (cxPolicy cx) == BuiltinArc,
        not (case M.lookup h (cxProg cx) of Just ([], CMk _ _ []) -> True; _ -> False),
        Just c <- calleeOf cx h 0 ->
          if h == cxSelf cx then close (TBr (cxEntry cx) [])
          else close (TTailCall c [])
      VApp h args
        | isPrimName cx h, M.notMember h arithOps, M.notMember h cmpOps -> do
            (env', core) <- delegate cx env h args
            Lower.lowerTail cx env' core
      VApp h args@(_ : _)
        | Just c <- calleeOf cx h (length args), h /= cxSelf cx, Lower.wholeFor (cxResult cx) (calleeResult c) ->
            lowerVal cx env te >>= Lower.unpackProduct cx (coreEnv env) (cxResult cx) >>= close . TRetProduct
        | Just c <- calleeOf cx h (length args) -> do
            as <- mapM (lowerVal cx env) args
            if h == cxSelf cx
              then do
                as' <- mapM (uncurry coerce) (zip as (cxEntryTys cx))
                close (TBr (cxEntry cx) as')
              else do
                when (calleeResult c /= cxResult cx) $ refuse ("a tail call to " ++ h ++ " answers " ++ show (calleeResult c) ++ ", this function " ++ show (cxResult cx))
                as' <- mapM (uncurry coerce) (zip as (calleeParams c))
                close (TTailCall c as')
      _ -> do
        r <- lowerVal cx env te
        v <- coerce r (cxResult cx)
        close (TRet v)

    inWords te = case te of
      PApp h _ -> "$product.pack" `isPrefixOf` h
      PRef k | Just (_, TProduct _) <- M.lookup k env -> True
      _ -> False

lowerBind :: Cx -> TEnv -> Key -> TE -> L TEnv
lowerBind cx env k a = case view a of
  VVar y | Just b <- M.lookup y env -> pure $ case snd b of
    -- another name for a product answered in registers names its words too
    TProduct n -> M.union (M.fromList
      [(KFact (Lower.productField (keyName k) i), value) | i <- [0 .. n - 1], Just value <- [M.lookup (KFact (Lower.productField (keyName y) i)) env]]) (M.insert k b env)
    _ -> M.insert k b env
  -- A call of a product twin answers its fields in registers: the words are
  -- bound under the names the shared lowering reads projections from.
  _ | Just _ <- Lower.productWidth cx (coreEnv env) (toCore a) -> do
        let name = keyName k
        env' <- Lower.lowerBind cx (coreEnv env) name (toCore a)
        value <- maybe (refuse "internal: a product binding without its value") pure (M.lookup name env')
        let facts = M.fromList [(KFact f, v) | (f, v) <- M.toList env', (name ++ "$result") `isPrefixOf` f]
        pure (M.insert k value (M.union facts env))
  _ | Just access <- Lower.vectorAccess cx (coreEnv env) (toCore a) -> do
        (env', result) <- Lower.lowerVector cx (coreEnv env) access
        let facts = M.fromList [(KFact f, v) | (f, v) <- M.toList env', "\0vector." `isPrefixOf` f]
        pure (M.insert k result (M.union facts env))
  _ -> do
    r <- lowerVal cx env a
    pure (M.insert k r env)

lowerCond :: Cx -> TEnv -> TE -> L VId
lowerCond cx env te = case view te of
  VLet k a b -> lowerBind cx env k a >>= \env' -> lowerCond cx env' b
  _ -> lowerVal cx env te >>= asPred

lowerVal :: Cx -> TEnv -> TE -> L (VId, Ty)
lowerVal cx env te = case view te of
  VCore -> Lower.lowerVal cx (coreEnv env) (toCore te)
  VVar k -> maybe (refuse "typed lowering: an unbound local") pure (M.lookup k env)
  VGlobal x -> lowerGlobal cx x
  VInt n -> int n
  VBool b -> nullaryValue 1 (if b then 1 else 0)
  VErr msg -> close (TUnreachable msg) >> throwError ()
  VTick -> when (polFuel (cxPolicy cx)) (emitDo OSafepoint) >> nullaryValue 0 0
  -- no cell to test: the twin answers the one shape the pattern names (Codegen.Lower)
  VTag _ _ c | VVar k <- view c, Just (_, TProduct _) <- M.lookup k env -> nullaryValue 1 1
  VTag 1 variant c -> do
    value@(x, ty) <- lowerVal cx env c
    p <- case (ty, variant) of
      (TPred, 1) -> pure x
      (TPred, 0) -> emit TPred (ONot x)
      _ -> asVal value >>= emit TPred . OTagTest 1 variant
    pure (p, TPred)
  VTag t v c -> do
    x <- lowerVal cx env c >>= asVal
    let op = if polTypedCase (cxPolicy cx) && isStaticNominalTid t then OVariantTest t v x else OTagTest t v x
    p <- emit TPred op
    pure (p, TPred)
  VLet k a b -> lowerBind cx env k a >>= \env' -> lowerVal cx env' b
  VIf c t f -> do
    p <- lowerCond cx env c
    (bt, _) <- newBlock []
    (bf, _) <- newBlock []
    close (TCondBr p bt [] bf [])
    open bt []
    rt <- ended (lowerVal cx env t)
    st <- traverse (const suspend) rt
    open bf []
    rf <- ended (lowerVal cx env f)
    sf <- traverse (const suspend) rf
    case (rt, rf, st, sf) of
      (Just r, Nothing, Just c', _) -> resume c' >> pure r
      (Nothing, Just r, _, Just c') -> resume c' >> pure r
      (Just r1, Just r2, Just c1, Just c2) -> do
        let jty = unify (snd r1) (snd r2)
        (bj, vj) <- newBlock1 jty
        resume c1
        vt <- coerce r1 jty
        close (TBr bj [vt])
        resume c2
        vf <- coerce r2 jty
        close (TBr bj [vf])
        open bj [(vj, jty)]
        pure (vj, jty)
      (Nothing, Nothing, _, _) -> throwError ()
      _ -> refuse "internal: inconsistent branch termination"
  VEqInt s n -> do
    ra <- lowerVal cx env s
    rb <- int n
    compareWith Eq ra rb
  VApp h args
    | isPrimName cx h, Just o <- M.lookup h arithOps, [a, b] <- args -> do
        x <- lowerVal cx env a >>= asVal
        y <- lowerVal cx env b >>= asVal
        v <- emit TVal (OArithVal o x y)
        pure (v, TVal)
    | isPrimName cx h, Just o <- M.lookup h cmpOps, [a, b] <- args -> do
        ra <- lowerVal cx env a
        rb <- lowerVal cx env b
        compareWith o ra rb
    | isPrimName cx h -> do
        (env', core) <- delegate cx env h args
        Lower.lowerVal cx env' core
    | Just c <- calleeOf cx h (length args) -> do
        when (case calleeResult c of TProduct _ -> True; _ -> False) (refuse ("a product worker call " ++ h ++ " outside a let binding"))
        as <- mapM (lowerVal cx env) args
        as' <- mapM (uncurry coerce) (zip as (calleeParams c))
        v <- emit (calleeResult c) (OCall c as')
        pure (v, calleeResult c)
    | otherwise -> do
        f <- lowerGlobal cx h >>= asVal
        as <- mapM (\a -> lowerVal cx env a >>= asVal) args
        v <- emit TVal (OApply f as)
        pure (v, TVal)
  where
    int n
      | intFitsWidth (policyWidth (cxPolicy cx)) n = (\v -> (v, TInt)) <$> emit TInt (OConstInt n)
      | otherwise = (\v -> (v, TVal)) <$> emit TVal (OBigInt n)
    -- == and != are deep unless both sides are small TInt; orderings use OCmpVal when either side may be T_BIGINT
    compareWith o ra rb = do
      p <- case (o, snd ra, snd rb) of
        (Eq, ta, tb) | ta /= TInt || tb /= TInt -> deep True ra rb
        (Ne, ta, tb) | ta /= TInt || tb /= TInt -> deep False ra rb
        (_, TInt, TInt) -> emit TPred (OCmp o (fst ra) (fst rb))
        _ -> do
          x <- asVal ra
          y <- asVal rb
          emit TPred (OCmpVal o x y)
      pure (p, TPred)
    deep eq ra rb = do
      x <- asVal ra
      y <- asVal rb
      emit TPred (OEqVal eq x y)
