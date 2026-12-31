{-# LANGUAGE LambdaCase #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}

-- Sol.Main.Statements — statement numbering, result-order/duplicate checks,
-- transactional escape analysis, realtime escape reporting, and AST helpers.

module Sol.Main.Statements where

import Data.List (isPrefixOf, nub, stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Effects (solPrimitiveClasses, withoutDeferredWork)
import Frontend.Syntax (MutClass (..))
import Frontend.Parser (immediateMarker, statementResult)
import qualified Frontend.Traverse as Traverse
import Sol.Lang
import Text.Read (readMaybe)

numberEvals :: [STop] -> ([STop], [Name])
numberEvals tops = (map fst numbered, [n | (_, Just n) <- numbered])
  where
    numbered = go (0 :: Int) tops
    go _ [] = []
    -- `>! e.` (see Frontend.Parser.evalDecl): an immediate statement. The
    -- flag travels in the name, so the cached Prepared needs no new field.
    go i (TEval (SBlock (SBind m [] _ : rest) fin) : more)
      | m == immediateMarker =
          let n = "topnow__" ++ show i
              body = if null rest then fin else SBlock rest fin
           in (TBind n [] [] body, Just n) : go (i + 1) more
    go i (TEval e : rest) =
      let n = "top__" ++ show i
       in (TBind n [] [] e, Just n) : go (i + 1) rest
    -- `x = > e.` (Frontend.Parser.resultDecl): statement i runs `e`; `x`
    -- reads statement i's committed result through its slot, typing `x` from
    -- `sname` so `e` is inferred once under its own statement identity.
    go i (TBind x [] [] r : more)
      | Just (p, e) <- resultBody r =
          let (sname, body) = case e of
                SBlock (SBind m [] _ : rest) fin | m == immediateMarker ->
                  ("topnow__" ++ show i, if null rest then fin else SBlock rest fin)
                _ -> ("top__" ++ show i, e)
              slot = SApp (SApp (SVar statementResult) (SInt (fromIntegral i))) (SLam [p] (SVar sname))
           in (TBind sname [] [] body, Just sname) : (TBind x [] [] slot, Nothing) : go (i + 1) more
    go i (t : rest) = (t, Nothing) : go i rest

-- The REPL numbers its statements after inference, which knew one by its place
-- among the `>` lines, or by the name that takes its result: from that to the
-- name it has here.
statementNames :: [STop] -> M.Map Name Name
statementNames tops = M.fromList (zip (inferredAs (1 :: Int) tops) (snd (numberEvals tops)))
  where
    inferredAs i = \case
      TEval _ : rest -> ("<eval " ++ show i ++ ">") : inferredAs (i + 1) rest
      TBind x [] [] r : rest | Just _ <- resultBody r -> x : inferredAs i rest
      _ : rest -> inferredAs i rest
      [] -> []

-- the body of a `x = > e.` definition: its thunk parameter and statement
resultBody :: SExpr -> Maybe (Name, SExpr)
resultBody r = case unmarkS r of
  SApp f (SLam [p] e) | SApp g _ <- unmarkS f, SVar h <- unmarkS g, h == statementResult -> Just (p, e)
  _ -> Nothing
  where
    unmarkS (SMark _ x) = unmarkS x
    unmarkS x = x

-- the statement results a program defines: name -> statement index
statementResults' :: [STop] -> M.Map Name Int
statementResults' tops = M.fromList
  [ (x, i) | TBind x [] [] r <- tops, Just _ <- [resultBody r]
  , SApp f _ <- [r], SApp _ (SInt k) <- [f], let i = fromIntegral k, i >= 0 ]

-- Discipline for statement results: only a statement may read one, and only
-- a statement after the one that binds it. A definition that read one would
-- stop being a pure function of its arguments.
resultOrderErrors :: [STop] -> M.Map Name Int -> [String]
resultOrderErrors tops results =
  [ "`" ++ d ++ "` reads statement result `" ++ x ++ "`: only a statement may read one (pass it as an argument)"
  | t@(TBind d _ _ _) <- tops, statementIndex d == Nothing, not (d `M.member` results)
  , x <- topFree t, x `M.member` results ]
  ++
  [ statementLabel d ++ " reads `" ++ x ++ "`, which statement " ++ show (j + 1) ++ " binds: a statement may read only results bound before it"
  | t@(TBind d _ _ _) <- tops, Just k <- [statementIndex d]
  , x <- topFree t, Just j <- [M.lookup x results], j >= k ]

-- A statement result is one value: a second `x = > e.` (or any other
-- definition of `x`) would otherwise read as another clause of `x`, the first
-- one silently winning while the second statement still runs.
resultDuplicateErrors :: [STop] -> M.Map Name Int -> [String]
resultDuplicateErrors tops results =
  [ "statement result `" ++ x ++ "` is bound " ++ show n ++ " times: a result name may be bound once"
  | x <- M.keys results
  , let n = length [() | TBind d _ _ _ <- tops, d == x], n > 1 ]

-- the names a definition refers to that it does not bind itself
topFree :: STop -> [Name]
topFree (TBind _ ps gs e) =
  let bound = S.fromList (concatMap Traverse.patVars ps ++ concat [Traverse.patVars p | GPat p _ <- gs])
   in nub [v | v <- concatMap Traverse.sFree (e : guardExprs gs), not (v `S.member` bound)]
topFree t = nub (topVars t)

-- the index of a numbered statement
statementIndex :: Name -> Maybe Int
statementIndex n = case (stripPrefix "top__" n, stripPrefix "topnow__" n) of
  (Just k, _) -> readMaybe k
  (_, Just k) -> readMaybe k
  _ -> Nothing

-- a `>!` statement's entry name (numberEvals), or a portable main's (below)
isImmediateStatement :: Name -> Bool
isImmediateStatement = isPrefixOf "topnow__"

-- A program with no statements runs its `main` as one. In a script (`.sol`)
-- that is a transaction, and a `main` that cannot be one is told to say `>!`.
-- A portable program (`.fpr`) has no such mark to write: it is compiled too,
-- where `main` simply runs. So its `main` is a transaction when it can be, and
-- an immediate statement when it reaches an operation that acts at once, as a
-- server's does. Only programs that were refused before run differently.
immediateMain :: Bool -> ([STop], [Name]) -> ([STop], [Name])
immediateMain portable (tops, [])
  | portable, or [True | TBind "main" [] _ _ <- tops], not (null (transactionalEscapes tops ["main"])) =
      (tops ++ [TBind immediateMainName [] [] (SVar "main")], [immediateMainName])
immediateMain _ numbered = numbered

immediateMainName :: Name
immediateMainName = "topnow__main"

-- Every operation that acts on the world outside the statement's
-- transaction: the prelude's five Now wrappers and the HAL primitives that
-- go through markEscape / guardImmediate / direct / fileImmediate (Sol.Hal).
-- A transactional `>` statement may not reach any of them; a `>!` may.
immediateOperations :: S.Set Name
immediateOperations = S.fromList (realtimeNames ++
  [ "Env.set", "Env.unset", "Fs.copyNow", "Fs.copyPublishNow", "Fs.removeNow", "Fs.renameNow", "IO.readLine", "Sys.readLine"
  , "Stream.stdin", "Stream.openRead", "Stream.openWrite", "Stream.readChunk", "Stream.readLine"
  , "Stream.readCsv", "Stream.writeChunk", "Sha256.stream", "Http.request", "Http.download"
  , "Proc.runNow", "Proc.streamNow", "Proc.inheritNow", "Proc.pipeline", "Proc.start"
  , "NativeGit.push", "NativeGit.commitNow"
  , "Serial.open", "Serial.write", "Serial.read", "Serial.expect", "Serial.close"
  , "Child.open", "Child.write", "Child.read", "Child.expect", "Child.wait", "Child.kill"
  -- the IO constructors behind the Now wrappers: `write p (NowSet s)` is writeNow
  , "Now", "NowSet", "NowAdd", "NowSh", "NowLine" ])

-- The capability token forms of those operations (Sol.Cap). They are as
-- immediate as the operation they guard, so the statement rule covers them.
-- They are kept out of `immediateOperations` because that set also feeds the
-- `| effect IO` check, and a function that holds a capability coeffect does
-- not declare IO as well (capabilities amendment, section 11).
tokenOperations :: S.Set Name
tokenOperations = S.fromList
  [ "Serial.openWith", "Proc.runWith", "Proc.streamWith", "Proc.inheritWith"
  , "Http.requestWith", "Http.downloadWith", "Fs.copyWith", "Fs.removeWith", "Fs.renameWith" ]

-- For each transactional statement (and a zero-arg `main` run as one), the
-- immediate operations it can reach through top-level references. A
-- statement that reaches one must be written `>!`; the check runs before
-- anything executes, so no statement of a refused script has run.
transactionalEscapes :: [STop] -> [Name] -> [(Name, [Name])]
transactionalEscapes tops roots =
  [ (r, found) | r <- roots, not (isImmediateStatement r)
  , let found = S.toList (S.intersection outside (reach r)), not (null found) ]
  where
    -- an observation is allowed: it changes nothing, and guarded retry
    -- already fails a statement that looked outside instead of re-running it
    -- (mutation classes, section 12.6). So is a compensable operation whose
    -- inverse the runtime keeps (stage 3); `NativeGit.commitNow` is not one
    -- of those yet.
    outside = S.filter (\n -> M.lookup n solPrimitiveClasses /= Just MObserve && n `notElem` ["Env.set", "Env.unset"]) (immediateOperations `S.union` tokenOperations)
    -- work handed to `Defer.run` lands after the commit, so the statement
    -- does not reach what it reaches
    refs = M.fromListWith (++) ([(n, topVars (later t)) | t@(TBind n _ _ _) <- tops] ++ [(n, topVars (later t)) | t@(TStruct n _ _) <- tops])
    later = \case
      TBind n ps gs e -> TBind n ps gs (withoutDeferredWork e)
      TStruct n sigs fs -> TStruct n sigs [(f, withoutDeferredWork e) | (f, e) <- fs]
      t -> t
    -- the Now wrappers are leaves: reaching one is the use; so is a statement
    -- result, which reads a committed value and does not run its statement
    results = statementResults' tops
    reach r = grow (S.singleton r) [r]
    grow seen [] = seen
    grow seen (n : rest)
      | n `S.member` outside || n `M.member` results = grow seen rest
      | otherwise =
          let next = [m | m <- M.findWithDefault [] n refs, not (m `S.member` seen)]
           in grow (foldr S.insert seen next) (next ++ rest)

-- "statement 3 (`>`)" for a diagnostic
statementLabel :: Name -> String
statementLabel n
  | n == immediateMainName = "`main` (run as an immediate statement)"
  | Just k <- statementIndex n = "statement " ++ show (k + 1) ++ (if isImmediateStatement n then " (`>!`)" else " (`>`)")
  | otherwise = "`" ++ n ++ "` (run as a transactional statement)"

-- Source line anchors for numbered statements (`top__i` / `topnow__i`),
-- matching both `> ...` / `>! ...` and `x = > ...` / `x = >! ...`.
statementAnchors :: FilePath -> String -> M.Map Name (FilePath, Int)
statementAnchors file src =
  M.fromList
    [ (prefix ++ show i, (file, ln))
      | (i, ln) <- zip [0 :: Int ..] [ln | (ln, l) <- zip [1 ..] (lines src), isStmtLine l],
        prefix <- ["top__", "topnow__"]
    ]
  where
    isStmtLine l
      | ">" `isPrefixOf` l = True
      | otherwise = case break (== '=') l of
          (lhs, '=' : rhs) | not (null lhs), not ("#" `isPrefixOf` lhs) ->
            ">" `isPrefixOf` dropWhile (`elem` (" \t" :: String)) rhs
          _ -> False

-- ---- realtime escape reporting --------------------------------------------

realtimeNames :: [Name]
realtimeNames = ["readNow", "writeNow", "appendNow", "shNow", "readLineNow"]

rtWhy :: Name -> String
rtWhy "readNow" = "re-reads the disk, not snapshotted, not validated at commit (transactional: readPath)"
rtWhy "writeNow" = "hits the disk before commit and survives a rollback (transactional: writePath)"
rtWhy "appendNow" = "appends before commit and survives a rollback (transactional: writePath)"
rtWhy "shNow" = "streams a command live; guarded retry stops on a later conflict (deferred: shq)"
rtWhy "readLineNow" = "reads stdin now; guarded retry stops on a later conflict (snapshot: input)"
rtWhy n = n

-- Count realtime uses in code this run can actually REACH.
--
-- Reachability matters because `use` splices a whole module in: a library
-- with one realtime helper would otherwise make every importer report an
-- escape it never performs, and a warning you learn to ignore is worse than
-- no warning. Roots are the `>` statements plus a zero-arg `main`; from
-- there we follow references. The five prelude wrappers that DEFINE the
-- escapes are not themselves counted as uses.
scanRealtime :: [STop] -> M.Map Name Int
scanRealtime tops =
  M.filterWithKey (\k _ -> k `elem` realtimeNames) $
    M.fromListWith (+) [(n, 1 :: Int) | (owner, n) <- uses, owner `S.member` live]
  where
    -- name -> body references, for every binding
    refs = M.fromListWith (++) [(n, topVars t) | t@(TBind n _ _ _) <- tops]
    structRefs = M.fromListWith (++) [(n, topVars t) | t@(TStruct n _ _) <- tops]
    allRefs = M.unionWith (++) refs structRefs
    rootNames = concat [topVars t | t@(TEval _) <- tops] ++ ["main"]
    live = S.insert "<eval>" (grow (S.fromList rootNames) rootNames)
    grow seen [] = seen
    grow seen (n : rest) =
      let next = [m | m <- M.findWithDefault [] n allRefs, not (m `S.member` seen)]
       in grow (foldr S.insert seen next) (next ++ rest)
    -- (enclosing binding, referenced name); `> ...` bodies are always live
    uses =
      [("<eval>", n) | t@(TEval _) <- tops, n <- topVars t]
        ++ [ (owner, n)
             | t <- tops,
               Just owner <- [ownerOf t],
               not (owner `elem` realtimeNames),
               n <- topVars t
           ]
    ownerOf (TBind n _ _ _) = Just n
    ownerOf (TStruct n _ _) = Just n
    ownerOf _ = Nothing

topVars :: STop -> [Name]
topVars (TBind _ _ gs e) = concatMap exprVars (e : guardExprs gs)
topVars (TEval e) = exprVars e
topVars (TStruct _ _ fs) = concatMap (exprVars . snd) fs
topVars _ = []

exprVars :: SExpr -> [Name]
exprVars = go
  where
    go (SMark _ e) = go e
    go (SVar n) = [n]
    go (SApp a b) = go a ++ go b
    go (SLam _ b) = go b
    go (SBlock ss b) = concatMap stmt ss ++ go b
    go (SCase s alts) = go s ++ concatMap (go . snd) alts
    go (SBin _ a b) = go a ++ go b
    go (SUnary _ a) = go a
    go (SDelay a) = go a
    go (SForce a) = go a
    go (SProj e _) = go e
    go (SRec fs) = concatMap (go . snd) fs
    go (SUpd e fs) = go e ++ concatMap (go . snd) fs
    go (STup es) = concatMap go es
    go (SList es) = concatMap go es
    go (SStrI segs) = concat [go e | SegExpr e <- segs]
    go (SWith _ p _ b) = go p ++ go b
    go (SPerform _ _ _ as) = concatMap go as
    go (SHandle arms b) = concatMap (go . shBody) arms ++ go b
    go (SExit x) = go x
    go (SStage l b) = go l ++ go b
    go _ = []
    stmt (SBind _ _ e) = go e
    stmt (SBindPat _ e) = go e
    stmt (SUnit e) = go e

-- Incremental REPL command parsing (formerly Sol.Main)
appendCommand :: Int -> [STop] -> [STop] -> [STop]
appendCommand offset accepted = (accepted ++) . map shiftTop
  where
    shift = transformE (\_ -> \case SMark n e -> SMark (offset + n) e; e -> e) S.empty
    shiftTop = \case
      TBind n ps gs e -> TBind n ps (map (mapGuardE shift) gs) (shift e)
      TEval e -> TEval (shift e)
      TStruct n ss fs -> TStruct n ss [(f, shift e) | (f, e) <- fs]
      TSig n ty pre -> TSig n ty [fmap (\(v, e) -> (v, shift e)) p | p <- pre]
      t -> t

-- F64/F32 operator sites resolve to F64.+ ... (native's float prims); Sol's
-- VM runs floats with its ordinary operators, so they lower to those
plainFloatOps :: STop -> STop
plainFloatOps t = case t of
  TBind n ps g b -> TBind n ps [case x of GBool e -> GBool (fe e); GPat p e -> GPat p (fe e) | x <- g] (fe b)
  TEval e -> TEval (fe e)
  TStruct n sigs fs -> TStruct n sigs [(f, fe e) | (f, e) <- fs]
  other -> other
  where
    fe = Traverse.transformE (\_ e -> case e of
      SBin op a b | op `elem` ["F32.+","F32.-","F32.*","F32./"] ->
        SApp (SVar "F32.ofF64") (SBin (drop 4 op) a b)
      SBin op a b | Just o <- floatOp op -> SBin o a b
      _ -> e) S.empty
    floatOp op = case break (== '.') op of
      (w, '.' : o) | w `elem` ["F64", "F32"], o `elem` ["+", "-", "*", "/", "<", "<=", ">", ">=", "==", "!="] -> Just o
      _ -> Nothing
