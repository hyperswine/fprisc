{-# LANGUAGE LambdaCase #-}
-- Safety.hs — the safe/unsafe line, drawn and ENFORCED.
--
-- The division (see docs/2026-08-25-SAFETY.md):
--
--   UNSAFE code is code whose WCET the compiler cannot see through:
--     * implicit recursion — a custom recursive function (self or
--       mutual), as opposed to the builtin/std recursion SCHEMES
--       (Vector.map/fold, Std.fold, ...) whose bounds are the scheme's
--     * and, transitively, code that leans on such functions OUTSIDE
--       the vetted library
--
--   The RULES:
--     1. every function in a recursive SCC MUST carry an explicit
--        signature of the form   f : unsafe T1 -> T2 .
--        No inference hides recursion.  Missing marker = compile error.
--     2. calling a MARKED-unsafe function from an unmarked function is
--        itself unsafe and requires a marker — UNLESS the callee is
--        LIBRARY code (the prelude or explicitly allow-listed modules).
--        The library is the vetted set: its recursive
--        internals are marked (rule 1 applies to it too — honesty),
--        but USING it is the sanctioned way to recurse, so the taint
--        stops at the library boundary.  "Core functions rather than
--        std functions" is exactly the taint this rule tracks.
--     3. safe functions need no signature and are preferred bare.
--        A function marked unsafe that the analysis finds safe gets a
--        note, not an error.
--
-- FPR_SAFETY_NO_TRUST=1 (native compile) believes no library: the trust
-- list is audited rather than applied, so a listed module's recursion and
-- calls into marked functions must be declared like anyone else's.
--
-- FPR_UNSAFE_SUGGEST=1 prints paste-ready signatures (with the
-- INFERRED types) for every violation, so adopting the discipline is
-- mechanical rather than archaeological.
module Safety (SafetyResult, checkSafety, safetyMeasures, safetyDiagnostics, safetySuggestions, safetyCheck, trustedLibraryPaths, trustedLibraryChecker, Measure (..), MeasureKind (..), measureCheck, recursionChecks, entryFacts, linearMaximum) where

import Data.Functor.Const (Const (..))
import Data.IORef (newIORef, readIORef, writeIORef)
import System.Directory (canonicalizePath, doesFileExist)
import System.Environment (lookupEnv)
import System.FilePath (splitSearchPath, takeDirectory, takeFileName, (</>))
import Home (fprHome)
import Data.Maybe (catMaybes)
import Data.Graph (SCC (..), stronglyConnComp)
import Data.List (intercalate, nub, isInfixOf, isPrefixOf, isSuffixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import qualified Diagnostic.Syntax as Diagnostic
import Frontend.Syntax
import Frontend.Traverse (bindingScope, bindsFunction, patVars, sFree, scopedChildren, unmark)
import Precond (logicalPred, reservedEntry, splitMeasure)
import Productivity (ProductivityResult (..), checkProductivity)


-- Explicit transitional trust policy for shipped library schemes and QOS
-- service plumbing. Qualification alone conveys no trust. These are source
-- allow-list entries, not proof certificates; local toolchain configuration
-- controls their resolution. New library files require an explicit entry:
-- tests/sol-checks/trust.sol (once tests/check_trust.py) refuses a std module
-- that is not listed here, and
-- docs/archive/2026-10-15-SAFETY-ALLOW-LIST-REVIEW.md records what each
-- module's unsafe helpers were (the review that admitted a module).
-- What an entry vouches for today is a row of std/trust.tsv, which the same
-- check holds to the source: an entry with no row vouches for nothing
-- (docs/2026-12-25-TRUST-LIST-TARGET.md).
homeRoots :: IO [FilePath]
homeRoots = do
  h <- fprHome
  extra <- lookupEnv "FPR_PATH"
  pure [root | root <- h : maybe [] splitSearchPath extra, not (null root)]

underRoots :: [FilePath] -> FilePath -> IO (Maybe FilePath)
underRoots [] _ = pure Nothing
underRoots (r : rs) rel = do
  let p = r </> rel
  ok <- doesFileExist p
  if ok then pure (Just p) else underRoots rs rel

platformTrustedEntries :: [FilePath] -> IO [FilePath]
platformTrustedEntries roots = do
  manifest <- underRoots roots "core/trusted-modules.txt"
  case manifest of
    Nothing -> pure []
    Just p -> do
      entries <- lines <$> readFile p
      pure [takeDirectory p </> line | line <- entries, c : _ <- [line], c /= '#']

trustedLibraryPaths :: IO (S.Set FilePath)
trustedLibraryPaths = do
  roots <- homeRoots
  shipped <- catMaybes <$> mapM (underRoots roots) approvedLibraries
  platform <- platformTrustedEntries roots
  S.fromList <$> mapM canonicalizePath (shipped ++ platform)

-- On-demand per-file trust check for Sol scripts and the REPL. Resolves and
-- canonicalizes only the approved library entries whose filename matches the
-- imported module (typically 1-4 files instead of all approvedLibraries).
--
-- FPR_SAFETY_NO_TRUST=1 switches it off here too, as for native compiles:
-- no library (and no trusted root script) is believed, so Sol's own libs
-- can be audited (tests/sol-checks/sol-lib-hidden-unsafe.sol).
trustedLibraryChecker :: IO (FilePath -> IO Bool)
trustedLibraryChecker = do
  noTrust <- (== Just "1") <$> lookupEnv "FPR_SAFETY_NO_TRUST"
  if noTrust then pure (\_ -> pure False) else trustingLibraryChecker

trustingLibraryChecker :: IO (FilePath -> IO Bool)
trustingLibraryChecker = do
  roots <- homeRoots
  platform <- platformTrustedEntries roots
  canonPlatform <- S.fromList <$> mapM canonicalizePath platform
  cacheRef <- newIORef M.empty
  let byBase = M.fromListWith (++) [(takeFileName rel, [rel]) | rel <- approvedLibraries]
      resolveBase base = do
        cache <- readIORef cacheRef
        case M.lookup base cache of
          Just resolved -> pure resolved
          Nothing -> do
            let rels = M.findWithDefault [] base byBase
            found <- catMaybes <$> mapM (underRoots roots) rels
            canonSet <- S.fromList <$> mapM canonicalizePath found
            writeIORef cacheRef (M.insert base canonSet cache)
            pure canonSet
  pure $ \mpath -> do
    let rawBase = takeFileName mpath
    if M.notMember rawBase byBase && S.null canonPlatform
      then pure False
      else do
        canon <- canonicalizePath mpath
        if S.member canon canonPlatform
          then pure True
          else S.member canon <$> resolveBase (takeFileName canon)

approvedLibraries :: [FilePath]
approvedLibraries =
  [ "sol/lib/auth.sol",
    "sol/lib/base.sol",
    "sol/lib/csv.sol",
    "sol/lib/fix.sol",
    "sol/lib/git.sol",
    "sol/lib/logic.sol",
    "sol/lib/matrix.sol",
    "sol/lib/ops.sol",
    "sol/lib/plot.sol",
    "sol/lib/plparse.sol",
    "sol/lib/proc.sol",
    "sol/lib/rand.sol",
    "sol/lib/ui.sol",
    "sol/lib/web.sol",
    "std/actor.fpr",
    "std/api.fpr",
    "std/apiclient.fpr",
    "std/apihttp.fpr",
    "std/apischeme.fpr",
    "std/txn.fpr",
    "std/binary.fpr",
    "std/browser.fpr",
    "std/cli.fpr",
    "std/clientcalc.fpr",
    "std/clock.fpr",
    "std/codata.fpr",
    "std/color.fpr",
    "std/config.fpr",
    "std/crypto.fpr",
    "std/decode.fpr",
    "std/digest.fpr",
    "std/ed25519.fpr",
    "std/effect.fpr",
    "std/encoding.fpr",
    "std/file.fpr",
    "std/fixedmap.fpr",
    "std/game.fpr",
    "std/geom.fpr",
    "std/glob.fpr",
    "std/sortedmap.fpr",
    "std/http.fpr",
    "std/hostfs.fpr",
    "std/javascript.fpr",
    "std/job.fpr",
    "std/journal.fpr",
    "std/keys.fpr",
    "std/json.fpr",
    "std/jsondoc.fpr",
    "std/keyedlist.fpr",
    "std/kvlines.fpr",
    "std/kvlog.fpr",
    "std/lens.fpr",
    "std/list.fpr",
    "std/listcore.fpr",
    "std/live.fpr",
    "std/livefields.fpr",
    "std/livejs.fpr",
    "std/livereload.fpr",
    "std/livewire.fpr",
    "std/log.fpr",
    "std/map.fpr",
    "std/math.fpr",
    "std/media.fpr",
    "std/mediajs.fpr",
    "std/mqtt.fpr",
    "std/ownedtransport.fpr",
    "std/mvu.fpr",
    "std/gameframe.fpr",
    "std/option.fpr",
    "std/order.fpr",
    "std/os.fpr",
    "std/parse.fpr",
    "std/path.fpr",
    "std/persistent.fpr",
    "std/poller.fpr",
    "std/proc.fpr",
    "std/program.fpr",
    "std/readiness.fpr",
    "std/reload.fpr",
    "std/reloadcatalog.fpr",
    "std/reloadgate.fpr",
    "std/reloadjournal.fpr",
    "std/reloadrows.fpr",
    "std/reloadsession.fpr",
    "std/result.fpr",
    "std/semver.fpr",
    "std/sha.fpr",
    "std/signkey.fpr",
    "std/std.fpr",
    "std/std.sol",
    "std/store.fpr",
    "std/stream.fpr",
    "std/string.fpr",
    "std/supervisor.fpr",
    "std/task.fpr",
    "std/tcp.fpr",
    "std/term.fpr",
    "std/test.fpr",
    "std/tls.fpr",
    "std/toml.fpr",
    "std/transport.fpr",
    "std/typedactor.fpr",
    "std/ui.fpr",
    "std/vector.fpr",
    "std/view.fpr",
    "std/watch.fpr",
    "std/wire.fpr",
    "std/ws.fpr"
  ]

data SafetyResult = SafetyResult
  { safetyDiagnostics :: [Diagnostic.Diagnostic],
    safetySuggestions :: [String],
    safetyMeasures :: M.Map Name Measure
  }

-- String projection for older callers. Native/Sol consume the named product.
safetyCheck :: S.Set Name -> S.Set Name -> [STop] -> [(Name, String)] -> ([String], [String])
safetyCheck builtins names tops notes = let result=checkSafety builtins names tops notes
  in (map Diagnostic.renderLegacyDiagnostic (safetyDiagnostics result),safetySuggestions result)
-- primitives whose inverse is the author's word (Effects.assertedInverse),
-- the cast that claims a mailbox's message type for a bare Int, and the wait
-- that claims the type of an answer: using one is a reason to be marked `unsafe`
assertedInverses :: [Name]
assertedInverses = ["Proc.runUndoable", "Handle.toActor", "Handle.await"]

-- `builtins`: the profile's primitives, which no top-level form defines.
-- `preludeNames`: the functions the allow-list vouches for.
checkSafety :: S.Set Name -> S.Set Name -> [STop] -> [(Name, String)] -> SafetyResult
checkSafety builtins preludeNames tops notes = SafetyResult errs suggests measTable
  where
    cg = callGraphOf builtins tops
    bindNames = cgBinds cg
    topSet = S.fromList bindNames
    callsOf = cgCalls cg
    sccs = cgSccs cg
    markedSigs =
      S.fromList
        [ n
          | TSig n _ pres <- tops,
            any (\p -> (fst <$> p) == Just "$unsafe") pres
        ]
    -- `unsafe program.` / `unsafe module.`: the blanket marker (parsed
    -- as a $module sig).  Every bind counts as marked, and the
    -- redundant-marker nag below is silenced -- blanket IS the loose
    -- mode.  Per-function sigs remain the strict mode for library code.
    blanket = S.member "$module" markedSigs
    -- Imported blanket declarations apply to their module, never the caller.
    scopedMarkers = [n | n <- S.toList markedSigs, "$module@" `isPrefixOf` n || ".$module" `isSuffixOf` n]
    moduleUnsafe n = any (owns n) scopedMarkers
    owns n marker
      | "$module@" `isPrefixOf` marker = drop (length "$module") marker `isInfixOf` n
      | otherwise = take (length marker - length "$module") marker `isPrefixOf` n
    marked = if blanket then S.union markedSigs topSet
             else markedSigs <> S.fromList [n | n <- bindNames, moduleUnsafe n]
    blessed n = S.member n preludeNames
    -- the allow-list vouches for a library, not for what its caller asserts:
    -- a marked function that takes the caller's word taints through it
    trusted g = blessed g && not (any (`elem` assertedInverses) (cgMentions cg g))
    recursive0 =
      S.fromList
        (concat [ns | CyclicSCC ns <- sccs]
           ++ [n | AcyclicSCC n <- sccs, n `elem` callsOf n])
    -- declared termination measures: verified by measureCheckCG below,
    -- shared with the std proof pass (StdBridge) so both see ONE language
    ((measTable, mErrs), prodRes) = recursionChecksCG cg tops
    proven = M.keysSet measTable
    productive = prodVerified prodRes
    -- a recursive local function cannot carry a signature or a measure, so
    -- its enclosing top-level function owes the marker whatever its own
    -- measure or productivity proves
    localRecs = cgLocalRec cg
    recursive = (recursive0 `S.difference` (proven `S.union` productive)) `S.union` S.fromList [n | n <- bindNames, not (null (localRecs n))]
    -- rule 2: taint from marked, non-library callees
    importedTaint n = any (\g -> S.member g marked && not (trusted g) && ('.' `elem` g || '@' `elem` g)) (callsOf n)
    taints n = any (\g -> S.member g marked && not (trusted g)) (callsOf n)
    -- main retains the local-entry policy, but imported unsafe assumptions
    -- must be explicit there too. Only the supplied allow-list stops taint.
    -- Rule 1 has no library exemption: recursion in the prelude or an
    -- allow-listed module must be measured or marked like anyone's (the
    -- allow-list only stops the taint at its boundary, rule 2).
    required =
      S.union
        recursive
        (S.fromList [n | n <- bindNames, (n /= "main" || importedTaint n), not (blessed n), taints n])
    violated = [n | n <- bindNames, S.member n required, not (S.member n marked)]
    why n
      | (l, shadows) : _ <- localRecs n, not (S.member n recursive0) || S.member n proven || S.member n productive =
          "its local function `" ++ l ++ "` is recursive" ++ (if shadows then ": in its body `" ++ l ++ "` is itself, not the `" ++ l ++ "` outside it" else "")
      | S.member n recursive, Just reason <- M.lookup n (prodRejectReasons prodRes) = "recursive (not proven productive: " ++ reason ++ ")"
      | S.member n recursive = "recursive"
      | otherwise = "calls an unsafe-marked function"
    errs =
      mErrs
        ++ prodDeclErrors prodRes
        ++ [ issue Diagnostic.SafetyError n (n ++ " is unsafe (" ++ why n ++ ") but has no explicit `" ++ n ++ " : unsafe ...` signature")
             | n <- violated
           ]
        ++ [ issue Diagnostic.SafetyError n (n ++ " is declared unsafe but the analysis finds it safe -- drop the marker (or keep it only if the WCET is opaque for another reason)")
             | not blanket,
               n <- S.toList marked,
               not (S.member n required),
               not (n == "main" && taints n),
               -- a marker that owns up to an unchecked inverse is not redundant
               not (any (`elem` assertedInverses) (cgMentions cg n)),
               S.member n topSet,
               not (blessed n),
               not (moduleUnsafe n)
           ]
    -- the suggestion must be SOURCE: the inferred type names this module's
    -- own types by their hash-qualified compile names (Caps@81bf...), which
    -- the signature grammar does not read.  Pasting one used to be
    -- silently dropped (qos's svc.fpr accumulated nine stale copies per
    -- function); now it would be a parse error.  Print the bare name.
    tyOf n = Diagnostic.unhashed (holed (maybe "_" id (M.lookup n (M.fromList notes))))
    -- rows aren't writable in the sig grammar: print '_' (the mono
    -- hole) for any {...} segment, balanced-brace aware
    holed [] = []
    holed ('{' : rest) = '_' : holed (dropBraces (1 :: Int) rest)
    holed (c : rest) = c : holed rest
    dropBraces 0 s' = s'
    dropBraces k ('{' : s') = dropBraces (k + 1) s'
    dropBraces k ('}' : s') = dropBraces (k - 1) s'
    dropBraces k (_ : s') = dropBraces k s'
    dropBraces _ [] = []
    suggests = [Diagnostic.unhashed n ++ " : unsafe " ++ tyOf n ++ " ." | n <- violated]

--------------------------------------------------------------------------------
-- the call graph: shared by the safe/unsafe line and the measure checker
--------------------------------------------------------------------------------

data CallGraph = CallGraph
  { cgBinds :: [Name],
    cgClauses :: Name -> [([SPat], [SGuard], SExpr)],
    cgCalls :: Name -> [Name],
    cgSccs :: [SCC Name],
    -- local functions (defined in a block) that call themselves: no local
    -- signature can mark or measure them, so their enclosing top-level
    -- function counts as recursive. Each comes with whether something outside
    -- it has its name, which its body then cannot reach
    cgLocalRec :: Name -> [(Name, Bool)],
    -- every free name a function's bodies mention, primitives included
    cgMentions :: Name -> [Name]
  }

callGraphOf :: S.Set Name -> [STop] -> CallGraph
callGraphOf builtins tops = CallGraph bindNames clausesOf callsOf sccs localRecOf mentionsOf
  where
    bindNames = nub [n | TBind n _ _ _ <- tops]
    topSet = S.fromList bindNames
    -- everything a name can mean when no local has it: a foreign function has
    -- a signature and no definition
    outside = S.unions [topSet, S.fromList [n | TSig n _ _ <- tops], builtins]
    clausesOf n = [(ps, g, b) | TBind n' ps g b <- tops, n' == n]
    refs (ps, g, b) =
      let bound = S.fromList (concatMap patVars ps)
          gbound = S.union bound (S.fromList (concatMap gPatVars g))
          gPatVars (GPat p _) = patVars p
          gPatVars (GBool _) = []
          gExprs = [e | gd <- g, e <- case gd of GBool e' -> [e']; GPat _ e' -> [e']]
       in topRefs2 gbound b ++ concatMap (topRefs2 bound) gExprs
    callsOf n = nub (concatMap refs (clausesOf n))
    mentionsOf n =
      nub
        ( concat
            [ coll gbound b ++ concatMap (coll bound) gExprs
              | (ps, g, b) <- clausesOf n,
                let bound = S.fromList (concatMap patVars ps),
                let gPatVars (GPat p _) = patVars p
                    gPatVars (GBool _) = [],
                let gbound = S.union bound (S.fromList (concatMap gPatVars g)),
                let gExprs = [e | gd <- g, e <- case gd of GBool e' -> [e']; GPat _ e' -> [e']]
            ]
        )
    -- free applied top-level names (same recipe as Infer's SCC pass)
    topRefs2 bound e = [n | n <- coll bound e, S.member n topSet]
    localRecOf n = nub (concatMap localRec (clausesOf n))
    localRec (ps, g, b) = guarded (S.fromList (concatMap patVars ps)) g
      where
        guarded bs [] = recIn bs b
        guarded bs (GBool e : rest) = recIn bs e ++ guarded bs rest
        guarded bs (GPat p e : rest) = recIn bs e ++ guarded (bs <> S.fromList (patVars p)) rest
    -- every block binding that calls itself, given the locals around it
    recIn bs = \case
      SMark _ x -> recIn bs x
      SApp a b -> recIn bs a ++ recIn bs b
      SLam ps x -> recIn (bs <> S.fromList ps) x
      SBlock stmts fin -> recBlock bs stmts fin
      SCase s as -> recIn bs s ++ concat [recIn (bs <> S.fromList (patVars p)) x | (p, x) <- as]
      SBin _ a b -> recIn bs a ++ recIn bs b
      SUnary _ a -> recIn bs a
      SDelay a -> recIn bs a
      SForce a -> recIn bs a
      SProj x _ -> recIn bs x
      SRec fs -> concatMap (recIn bs . snd) fs
      SUpd m as -> recIn bs m ++ concatMap (recIn bs . snd) as
      STup es -> concatMap (recIn bs) es
      SList es -> concatMap (recIn bs) es
      SStrI segs -> concat [recIn bs x | SegExpr x <- segs]
      _ -> []
    recBlock bs [] fin = recIn bs fin
    recBlock bs (SBind n ps x : rest) fin =
      [(n, S.member n bs || S.member n outside) | callsItself bs n ps x] ++ recIn (bs <> S.fromList (n : ps)) x ++ recBlock (S.insert n bs) rest fin
    recBlock bs (SBindPat p x : rest) fin = recIn bs x ++ recBlock (bs <> S.fromList (patVars p)) rest fin
    recBlock bs (SUnit x : rest) fin = recIn bs x ++ recBlock bs rest fin
    -- A function calls itself when its body uses its name. A value has its own
    -- name in scope only when nothing else is called that (bindingScope), and
    -- then only a function it selects can call it:
    -- `step = if up then (fn n -> step (n + 1)) else (fn n -> n)`.
    callsItself bs n ps x
      | bindsFunction ps x = n `elem` coll (S.fromList ps) x
      | otherwise = S.notMember n bs && S.notMember n outside && n `elem` selected S.empty x
    -- What the functions a right side can select use. These are the shapes
    -- tieInitializer (Frontend.Desugar.Typed) ties to their own name. It
    -- refuses a right side that names itself anywhere else (`xs = 1 :: xs`),
    -- and a marker would not change that, so none is asked for here.
    selected bs = \case
      SMark _ x -> selected bs x
      SLam ps x -> coll (bs <> S.fromList ps) x
      SCase _ as -> concat [selected (bs <> S.fromList (patVars p)) x | (p, x) <- as]
      SBlock stmts fin -> selected (bs <> S.fromList (concatMap stmtVars stmts)) fin
      SBin ">>" _ x -> selected bs x
      _ -> []
    stmtVars = \case
      SBind n _ _ -> [n]
      SBindPat p _ -> patVars p
      SUnit _ -> []
    coll :: S.Set Name -> SExpr -> [Name]
    coll bs = \case
      SMark _ x -> coll bs x
      SVar v | not (S.member v bs) -> [v]
      SApp a b -> coll bs a ++ coll bs b
      SLam ps x -> coll (bs <> S.fromList ps) x
      SBlock stmts fin -> gos bs stmts fin
      SCase s as -> coll bs s ++ concat [coll (bs <> S.fromList (patVars p)) x | (p, x) <- as]
      SBin _ a b -> coll bs a ++ coll bs b
      SUnary _ a -> coll bs a
      SDelay a -> coll bs a
      SForce a -> coll bs a
      SProj x _ -> coll bs x
      SRec fs -> concatMap (coll bs . snd) fs
      SUpd m as -> coll bs m ++ concatMap (coll bs . snd) as
      STup es -> concatMap (coll bs) es
      SList es -> concatMap (coll bs) es
      SStrI segs -> concat [coll bs x | SegExpr x <- segs]
      _ -> []
    gos bs [] fin = coll bs fin
    gos bs (SBind n ps x : rest) fin = coll (bindingScope bs n ps x) x ++ gos (S.insert n bs) rest fin
    gos bs (SBindPat p x : rest) fin = coll bs x ++ gos (bs <> S.fromList (patVars p)) rest fin
    gos bs (SUnit x : rest) fin = coll bs x ++ gos bs rest fin
    sccs = stronglyConnComp [(n, n, callsOf n) | n <- bindNames]

--------------------------------------------------------------------------------
-- declared termination measures
--------------------------------------------------------------------------------
--
-- `f : (x : T | measure e) -> ...` (or `(x : T | x >= 0 and measure x)`) is
-- the user's half of the bargain: they NAME what decreases, the compiler
-- verifies the easy obligations.  At every call from f into its recursive
-- group (f itself, or the whole mutually recursive SCC when every member
-- declares a measure) the CALLEE's measure, evaluated on the call's
-- arguments, must be below the CALLER's measure on its parameters:
--
--   * STRUCTURALLY: the callee's measured argument is a strict subterm of
--     the caller's measured value, bound by pattern matching; or
--   * LINEARLY: by at least 1, with a FLOOR (measure >= 0) derivable from
--     the clause guards, the case path, or the signature's own value
--     preconditions.
--
-- A verified measure lifts the group out of the unsafe rule: it is PROVEN
-- terminating, with at most measure(entry)/step + 1 calls in total.  That
-- bound is the datum the std proof pass turns into a cost equation
-- (StdCheck), so there is exactly one measure language.  Verification
-- failure is a loud error: the user claimed a measure.

data MeasureKind
  = MStructural Name -- descent bounds depth by len(param); fanout needs a separate cost proof
  | MLinear (M.Map Name Integer) Integer -- coefficients over the parameters, plus a constant; >= 0 wherever a call happens
  deriving (Eq, Show)

data Measure = Measure
  { mFn :: Name,
    mParams :: [Name], -- canonical parameter names (first clause); the measure is over these
    mKind :: MeasureKind,
    mStep :: Integer, -- every call in the group lowers the measure by at least this
    mFloor :: Integer, -- a linear measure is at least this wherever the group makes such a call (0 for a structural one)
    mGroup :: [Name] -- the recursive group this measure was verified with
  }
  deriving (Eq, Show)

data Delta = Structural | Lin Integer Integer -- how the measure changed, and its floor at the call

-- Run both checks on the original clauses, before lifting handler lambdas.
-- A delayed constructor is a productivity witness, never a time bound.
recursionChecks :: [STop] -> ((M.Map Name Measure, [Diagnostic.Diagnostic]), ProductivityResult)
recursionChecks tops = recursionChecksCG (callGraphOf S.empty tops) tops

recursionChecksCG :: CallGraph -> [STop] -> ((M.Map Name Measure, [Diagnostic.Diagnostic]), ProductivityResult)
recursionChecksCG cg tops =
  let checked = measureCheckCG cg tops
      declared = S.fromList [n | TSig n _ pres <- tops, pr@(Just (_, p)) <- pres, not (reservedEntry pr), (Just _, _) <- [splitMeasure p]]
      skip = M.keysSet (fst checked) `S.union` declared
  in (checked, checkProductivity tops (cgSccs cg) (cgClauses cg) (cgCalls cg) skip)

measureCheck :: [STop] -> (M.Map Name Measure, [String])
measureCheck tops = let (measures,errors)=measureCheckCG (callGraphOf S.empty tops) tops
  in (measures,map Diagnostic.renderLegacyDiagnostic errors)

measureCheckCG :: CallGraph -> [STop] -> (M.Map Name Measure, [Diagnostic.Diagnostic])
measureCheckCG cg tops = (M.fromList [(mFn m, m) | m <- concat oks], concat errs)
  where
    measureOf = M.fromList [(n, e) | TSig n _ pres <- tops, pr@(Just (_, p)) <- pres, not (reservedEntry pr), (Just e, _) <- [splitMeasure p]]
    -- the signature's value preconditions are facts inside the body: each with
    -- its parameter's position and the name it gives that parameter
    sigFacts n = [(i, v, r) | TSig n' _ pres <- tops, n' == n, (i, pr@(Just (v, p))) <- zip [0 ..] pres, not (reservedEntry pr), (_, Just r) <- [splitMeasure p]]
    cycles = [ns | CyclicSCC ns <- cgSccs cg]
    groupOf n = case [ns | ns <- cycles, n `elem` ns] of (ns : _) -> ns; [] -> [n]
    groups = nub [groupOf n | n <- M.keys measureOf]
    (oks, errs) = unzip (map checkGroup groups)
    firstClause n = case cgClauses cg n of (c : _) -> Just c; [] -> Nothing
    -- the first clause's names, except that a parameter the measure is over
    -- has the measure's name for it
    pnamesOf n = case firstClause n of
      Just (ps, _, _) -> [M.findWithDefault (maybe ("$p" ++ show i) id (pnameOf p)) i measured | (i, p) <- zip [0 :: Int ..] ps]
      Nothing -> []
      where measured = M.fromList [(i, v) | (v, i) <- M.toList (placesOf n)]
    -- Which parameter each name in a measure is. The signature keeps the name
    -- of a parameter that has a predicate; of another it keeps none
    -- (Frontend.Parser), so that one is where a clause that binds all of the
    -- measure's names has it.
    placesOf n = case [here | (ps, _, _) <- cgClauses cg n, let here = placesIn names ps, M.keysSet here == names, M.isSubmapOf known here] of
      here : _ -> here
      [] -> known
      where
        names = linVars (measureOf M.! n)
        known = M.fromList [(v, i) | TSig n' _ pres <- tops, n' == n, (i, Just (v, _)) <- zip [0 ..] pres, S.member v names]
    arityOf n = maybe 0 (\(ps, _, _) -> length ps) (firstClause n)
    checkGroup grp
      | not (null missing) =
          ( [],
            [ issue Diagnostic.MeasureError n (n ++ ": measure declared but the recursion is MUTUAL with " ++ intercalate ", " missing ++ ", which " ++ (if length missing == 1 then "declares" else "declare") ++ " no measure -- every function in the cycle needs one")
              | n <- grp,
                M.member n measureOf
            ]
          )
      | not (null es) = ([], es)
      | otherwise = ([Measure n (pnamesOf n) (kindOf n) step groupFloor grp | n <- grp], [])
      where
        missing = [g | g <- grp, not (M.member g measureOf)]
        gtab = M.fromList [(g, (measureOf M.! g, placesOf g, arityOf g)) | g <- grp]
        results = [(n, measureErrs cg gtab n (sigFacts n) (cgClauses cg n)) | n <- grp]
        es = concat [e | (_, (e, _)) <- results]
        steps = concat [[1 | Structural <- ds] ++ [negate d | Lin d _ <- ds] | (_, (_, ds)) <- results]
        step = if null steps then 1 else minimum steps
        floors = [lo | (_, (_, ds)) <- results, Lin _ lo <- ds]
        groupFloor = if null floors then 0 else minimum floors
        kindOf n =
          let (_, ds) = maybe ([], []) id (lookup n results)
              mexpr = measureOf M.! n
           in case (mexpr, [() | Structural <- ds], linE mexpr) of
                (SVar x, _ : _, _) -> MStructural x
                (_, _, Just (cm, km)) -> MLinear (M.filter (/= 0) cm) km
                (SVar x, _, _) -> MStructural x
                _ -> MLinear M.empty 0

pnameOf :: SPat -> Maybe Name
pnameOf (PVar v) = Just v
pnameOf (PSig v _) = Just v
pnameOf _ = Nothing

-- Certify a traversal from its clauses, never its spelling. The wrapper
-- passes the original callback to a worker which only applies it to the
-- current head, carries it unchanged over the tail and never lets it escape.
-- The terminal expression must not see the callback (including shadowing).
mapsHeads :: CallGraph -> Name -> Bool
mapsHeads cg name
  | [([PVar f,PVar xs],[],body)] <- cgClauses cg name
  , (SVar worker,[vf,vxs,nil]) <- mspine body []
  , worker `notElem` [f,xs], var f vf, var xs vxs, var "Nil" nil
  , [([PVar g,PVar ys,PVar acc],[],loop)] <- cgClauses cg worker
  , SCase scrut [(PCon "Nil" [],done),(PCon "Cons" [PVar x,PVar rest],next)] <- unmark loop
  , var ys scrut
  , (SVar finish,[a]) <- mspine done [], var acc a
  , (SVar self,[vg,tailArg,cell]) <- mspine next [], self == worker
  , var g vg, var rest tailArg
  , SBin "::" hd tl <- unmark cell, var acc tl
  , (SVar apply,[arg]) <- mspine hd [], apply == g, var x arg
  , let names = [g,ys,acc,x,rest,worker,finish]
  = f /= xs && length (nub names) == length names
  | otherwise = False
  where var v e = case unmark e of SVar w -> w == v; _ -> False

-- the parameters of a clause that have one of these names
placesIn :: S.Set Name -> [SPat] -> M.Map Name Int
placesIn names ps = M.fromList [(v, i) | (i, p) <- zip [0 ..] ps, Just v <- [pnameOf p], S.member v names]

-- What is known at a point in a clause. A name bound again means something
-- else from there on, so every local gets a name of its own (`n#3`: no source
-- name has a `#`), and the facts, the strict subterms and the calls are in
-- those names. A parameter keeps its name, which is the one the measure uses.
data Known = Known
  { knNames :: M.Map Name Name, -- each local in scope, and its own name
    knCount :: Int, -- bindings passed so far
    knFacts :: [(SExpr, Name, SExpr)],
    knSmaller :: S.Set Name -- strict subterms of the measured value
  }

bindLocals :: [Name] -> Known -> Known
bindLocals ns k = k {knNames = M.fromList [(n, n ++ "#" ++ show (knCount k)) | n <- ns] `M.union` knNames k, knCount = knCount k + 1}

-- an expression in those names, as far as a comparison of linear forms reaches
ownNames :: Known -> SExpr -> SExpr
ownNames k = go
  where
    go e = case e of
      SMark _ x -> go x
      SVar v -> SVar (M.findWithDefault v v (knNames k))
      SApp a b -> SApp (go a) (go b)
      SBin o a b -> SBin o (go a) (go b)
      SUnary o a -> SUnary o (go a)
      _ -> e

-- one clause at a time; a clause with no group calls owes nothing.
-- Returns the errors and, per verified call, how the measure dropped.
measureErrs :: CallGraph -> M.Map Name (SExpr, M.Map Name Int, Int) -> Name -> [(Int, Name, SExpr)] -> [([SPat], [SGuard], SExpr)] -> ([Diagnostic.Diagnostic], [Delta])
measureErrs cg gtab n sigFacts cls = (concat es, concat ds)
  where
    emit=issue Diagnostic.MeasureError n
    (mexpr, places, _) = gtab M.! n
    (es, ds) = unzip (zipWith chk [1 :: Int ..] cls)
    mvars = linVars mexpr
    chk ci (ps, g, b)
      | null calls = ([], [])
      | M.keysSet here /= mvars =
          ([emit (n ++ " (clause " ++ show ci ++ "): the measure names a param this clause does not bind as a plain variable")], [])
      | (v, i) : _ <- [(v, i) | (v, i) <- M.toList here, M.lookup v places /= Just i] =
          ([emit (n ++ " (clause " ++ show ci ++ "): " ++ v ++ " is parameter " ++ show (i + 1) ++ " of this clause and "
            ++ maybe "no parameter" (\j -> "parameter " ++ show (j + 1)) (M.lookup v places) ++ " of the measure -- name the parameters in the signature's order")], [])
      | otherwise = (concat [e | Left e <- calls], [d | Right d <- calls])
      where
        here = placesIn mvars ps
        params = concatMap patVars ps
        entry = Known (M.fromList [(v, v) | v <- params]) 0 (entrySigFacts ++ priorFacts) S.empty
        -- a precondition speaks of a parameter by the signature's name for it
        entrySigFacts = concat
          [ msConj (renameVars (M.singleton v (maybe (v ++ "#") id (pnameOf p))) (logicalPred r))
            | (i, v, r) <- sigFacts, p : _ <- [drop i ps] ]
        -- The one guard of an earlier clause with the same parameters did not
        -- hold. That is a fact when it is one comparison: of `a and b`, either
        -- may be the false one.
        priorFacts = concat [msNeg (ren ge) | (ps', [GBool ge], _) <- take (ci - 1) cls, Just ren <- [renamer ps' ps]]
        renamer ps' ps2
          | length ps' == length ps2,
            Just vs' <- mapM pnameOf ps',
            Just vs2 <- mapM pnameOf ps2 =
              -- a name that is no parameter there is not this clause's either
              Just (renameVars (M.fromList (zip vs' vs2) `M.union` M.fromList [(v, v ++ "#") | v <- vs2]))
          | otherwise = Nothing
        -- Only a complete, unguarded RHS over the measured list qualifies.
        -- The missing final parameter is its head, a strict subterm. Check
        -- captured arguments normally so no other recursive use escapes.
        calls
          | null g, SVar xs <- mexpr
          , (SVar walk,[callback,input]) <- mspine b []
          , SVar v <- unmark input, v == xs, walk `notElem` params
          , M.notMember walk gtab
          , (SVar callee,args) <- mspine callback [], callee `notElem` params
          , Just (SVar measured,calleePlaces,arity) <- M.lookup callee gtab
          , length args + 1 == arity, M.lookup measured calleePlaces == Just (length args)
          , mapsHeads cg walk
          = Right Structural : map callErr (concatMap (collect entry) args)
          | otherwise = map callErr (guarded entry g)
        -- a guard may call the group too, before what it says is known
        guarded k [] = collect k b
        guarded k (GBool e : rest) = collect k e ++ guarded k {knFacts = knFacts k ++ msConj (ownNames k e)} rest
        guarded k (GPat p e : rest) = collect k e ++ guarded (matched k e p) rest
        callErr (callee, args, k)
          | length args < ar =
              Left [emit (n ++ " (clause " ++ show ci ++ "): " ++ callee ++ " is used as a value (" ++ show (length args) ++ " of " ++ show ar ++ " arguments), so it can be called with any arguments and the measure cannot be verified -- call it directly with all its arguments")]
          | structuralOk = Right Structural
          | Just d <- linDelta, d <= -1 =
              case floorOf (knFacts k) of
               Just lo -> Right (Lin d lo)
               Nothing ->
                Left [ emit (n ++ " (clause " ++ show ci ++ "): the measure decreases at the call to " ++ callee ++ " but its FLOOR (measure >= 0) is not derivable from the guards -- add a base clause/branch guarded on the measure (e.g. `| x <= 0 = ...`) or a precondition (`x >= 0 and measure x`)") ]
          | Just d <- linDelta =
              Left [emit (n ++ " (clause " ++ show ci ++ "): the measure does not decrease at the call to " ++ callee ++ " (delta " ++ show d ++ ", need <= -1)")]
          | v : _ <- [v | a <- M.elems measured, v <- sFree a, S.member v mvars, M.lookup v (knNames k) /= Just v] =
              Left [emit (n ++ " (clause " ++ show ci ++ "): the call to " ++ callee ++ " uses " ++ v ++ ", which the body binds again: it is not the measured parameter there -- rename the binding")]
          | otherwise =
              Left [emit (n ++ " (clause " ++ show ci ++ "): the call to " ++ callee ++ " has arguments outside the linear fragment and is not a structural descent -- the measure cannot be verified")]
          where
            (cm, calleePlaces, ar) = gtab M.! callee
            -- the arguments the callee's measure is over
            measured = M.mapMaybe (\i -> case drop i args of a : _ -> Just a; [] -> Nothing) calleePlaces
            -- the callee's measured argument is a strict subterm of the caller's measured value
            structuralOk = case cm of
              SVar x | Just a <- M.lookup x measured, SVar w <- ownNames k a -> S.member w (knSmaller k)
              _ -> False
            -- callee measure on the arguments, minus caller measure on the parameters
            linDelta = do
              (cNew, kNew) <- linE (substMany (M.map (ownNames k) measured) cm)
              (cOld, kOld) <- linE mexpr
              let dc = M.filter (/= 0) (M.unionWith (+) cNew (M.map negate cOld))
              if M.null dc then Just (kNew - kOld) else Nothing
        -- the greatest lower bound the facts give the measure, when it is
        -- not negative
        floorOf facts =
          case linE mexpr of
            Just (cm, km)
              | M.null (M.filter (/= 0) cm) -> atLeastZero [km]
              | otherwise ->
                  -- measure m = <cm.x> + km, fact <fc.x> >= flo with
                  -- fc == cm gives m >= flo + km: the floor holds when
                  -- flo + km >= 0.
                  atLeastZero
                    [ flo + km
                      | (fc, flo) <- concatMap factGe facts,
                        M.filter (/= 0) (M.unionWith (+) fc (M.map negate cm)) == M.empty
                    ]
            Nothing -> Nothing
        atLeastZero los = case filter (>= 0) los of [] -> Nothing; xs -> Just (maximum xs)
    -- walk an expression: every call into the group, with its arguments and
    -- what is known there
    collect :: Known -> SExpr -> [(Name, [SExpr], Known)]
    collect k e = case e of
      SMark _ x -> collect k x
      SBlock ss fin -> block k ss fin
      SCase sc arms -> collect k sc ++ concat [collect (matched k sc pt) bdy | (pt, bdy) <- arms]
      SVar _ -> application
      SApp _ _ -> application
      -- the names a child is handed are the ones bound around it in here
      _ -> getConst (scopedChildren (\bound x -> Const (collect (if S.null bound then k else bindLocals (S.toList bound) k) x)) id S.empty e)
      where
        application =
          let (h, as) = mspine e []
           in ( case h of
                  SVar hn | M.notMember hn (knNames k), Just (_, _, ar) <- M.lookup hn gtab, length as >= ar -> [(hn, take ar as, k)]
                  -- unapplied or partially applied: the function escapes as a
                  -- value and may be called anywhere, so no decrease is provable
                  SVar hn | M.notMember hn (knNames k), M.member hn gtab -> [(hn, as, k)]
                  SVar _ -> []
                  _ -> collect k h
              )
                ++ concatMap (collect k) as
    block k [] fin = collect k fin
    block k (st : rest) fin = case st of
      SBind x ps rhs -> collect (if bindsFunction ps rhs then bindLocals (x : ps) k else k) rhs ++ block (bindLocals [x] k) rest fin
      SBindPat pt rhs -> collect k rhs ++ block (matched k rhs pt) rest fin
      SUnit x -> collect k x ++ block k rest fin
    -- what holds once this pattern has matched this value
    matched k sc pt = k' {knFacts = knFacts k ++ facts, knSmaller = knSmaller k `S.union` S.fromList below}
      where
        k' = bindLocals (patVars pt) k
        value = ownNames k sc
        facts = case pt of
          PCon "True" [] -> msConj value
          PCon "False" [] -> msNeg value
          _ -> []
        below = case (pt, value) of
          (PVar _, _) -> [] -- an alias, NOT smaller
          (PSig _ _, _) -> [] -- the same value again
          (_, SVar y) | S.member y (knSmaller k) || isMeasured y -> [knNames k' M.! v | v <- patVars pt]
          _ -> []
        isMeasured y = case mexpr of SVar x -> x == y; _ -> False

-- Helpers

-- What a function's signature preconditions say about its parameters on
-- entry, as `linear form >= bound`.
entryFacts :: [STop] -> Name -> [(M.Map Name Integer, Integer)]
entryFacts tops n = concatMap factGe (concat [msConj r | TSig n' _ pres <- tops, n' == n, pr@(Just (_, p)) <- pres, not (reservedEntry pr), (_, Just r) <- [splitMeasure p]])

-- The greatest value of `form + constant` under such facts: a fact on the
-- same form, or else every parameter at its own bound.
linearMaximum :: [(M.Map Name Integer, Integer)] -> (M.Map Name Integer, Integer) -> Maybe Integer
linearMaximum facts (form0, constant)
  | M.null form = Just constant
  | otherwise = case [negate lo | (f, lo) <- known, f == M.map negate form] ++ maybe [] pure (sum <$> traverse greatest (M.toList form)) of
      [] -> Nothing
      xs -> Just (minimum xs + constant)
  where
    form = M.filter (/= 0) form0
    known = [(M.filter (/= 0) f, lo) | (f, lo) <- facts]
    greatest (x, c)
      -- a fact k*x >= lo bounds c*x above when k and c have opposite signs
      | null uppers = Nothing
      | otherwise = Just (minimum uppers)
      where uppers = [timesFloor (abs c) (negate lo) (abs k) | (f, lo) <- known, [(y, k)] <- [M.toList f], y == x, signum k == negate (signum c)]
    -- |k|*z <= u for an integer z gives |c|*z <= |c| * floor (u / |k|)
    timesFloor c u k = c * (u `div` k)

-- the linear fragment: coeff map + constant
linE :: SExpr -> Maybe (M.Map Name Integer, Integer)
linE e = case e of
  SInt k -> Just (M.empty, k)
  SVar v -> Just (M.singleton v (1 :: Integer), 0)
  SBin "+" a b -> comb (+) a b
  SBin "-" a b -> do (ca, ka) <- linE a; (cb, kb) <- linE b; Just (M.unionWith (+) ca (M.map negate cb), ka - kb)
  SUnary "-" a -> do (ca, ka) <- linE a; Just (M.map negate ca, negate ka)
  SBin "*" (SInt k) b -> do (cb, kb) <- linE b; Just (M.map (* k) cb, k * kb)
  SBin "*" a (SInt k) -> do (ca, ka) <- linE a; Just (M.map (* k) ca, k * ka)
  _ -> Nothing
  where
    comb f a b = do (ca, ka) <- linE a; (cb, kb) <- linE b; Just (M.unionWith (+) ca cb, f ka kb)

linVars :: SExpr -> S.Set Name
linVars e = maybe S.empty (M.keysSet . M.filter (/= 0) . fst) (linE e)

-- comparison atoms -> "linform >= lo" normal form
factGe :: (SExpr, Name, SExpr) -> [(M.Map Name Integer, Integer)]
factGe (a, op, b) = case (linE a, linE b) of
  (Just (ca, ka), Just (cb, kb)) ->
    let dAB = (M.filter (/= 0) (M.unionWith (+) ca (M.map negate cb)), ka - kb)
        dBA = (M.filter (/= 0) (M.unionWith (+) cb (M.map negate ca)), kb - ka)
        ge (c, k) lo = [(c, lo - k)]
     in case op of
          ">" -> ge dAB 1
          ">=" -> ge dAB 0
          "<" -> ge dBA 1
          "<=" -> ge dBA 0
          "==" -> ge dAB 0 ++ ge dBA 0
          _ -> []
  _ -> []

msConj :: SExpr -> [(SExpr, Name, SExpr)]
msConj e = case e of
  SBin "and" a b -> msConj a ++ msConj b
  SBin op a b | op `elem` mCmps -> [(a, op, b)]
  _ -> []

msNeg :: SExpr -> [(SExpr, Name, SExpr)]
msNeg e = case e of
  SBin op a b | Just op' <- lookup op negPairs -> [(a, op', b)]
  _ -> []
  where
    negPairs = [("==", "!="), ("!=", "=="), ("<", ">="), (">=", "<"), (">", "<="), ("<=", ">")]

mCmps :: [Name]
mCmps = ["==", "!=", "<", "<=", ">", ">="]

substMany :: M.Map Name SExpr -> SExpr -> SExpr
substMany sub = goSub
  where
    goSub e = case e of
      SVar v -> M.findWithDefault (SVar v) v sub
      SApp a b -> SApp (goSub a) (goSub b)
      SBin o a b -> SBin o (goSub a) (goSub b)
      SUnary o a -> SUnary o (goSub a)
      _ -> e

renameVars :: M.Map Name Name -> SExpr -> SExpr
renameVars ren = goR
  where
    goR e = case e of
      SVar v -> SVar (M.findWithDefault v v ren)
      SApp a b -> SApp (goR a) (goR b)
      SBin o a b -> SBin o (goR a) (goR b)
      SUnary o a -> SUnary o (goR a)
      _ -> e

mspine :: SExpr -> [SExpr] -> (SExpr, [SExpr])
mspine (SMark _ e) acc = mspine e acc
mspine (SApp f a) acc = mspine f (a : acc)
mspine h acc = (h, acc)

issue :: Diagnostic.DiagnosticCode -> Name -> String -> Diagnostic.Diagnostic
issue code owner = Diagnostic.aboutDefinition owner . Diagnostic.diagnostic code Nothing
