-- Private Base scalar workers. Public arities and function values stay
-- general. This pass runs after all source safety/ownership checking.
module Workers (workerizeWithProducts, ScalarSignatures, internalWorker, scalarPrimitives,
               Agreement(..), scalarWorkersWith) where

import Codegen.IR (arityCeiling)
import Core.Primitives (scalarPrimitives, entryTickName)
import Core.Syntax (Core(..), Prog)
import Core.Opt.ProductParameters
import Compiler.DataLayout (Kind(..))
import KernelKinds (verifyComponent)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.List (foldl',isPrefixOf)
import Data.Graph (SCC(..), flattenSCC, stronglyConnComp)

prefix :: String
prefix = "$worker."
internalWorker :: String -> Bool
internalWorker = isPrefixOf prefix
ops :: [String]
ops = ["+","-","*","/","==","!=","<",">","<=",">="]
spine :: Core -> (Core,[Core])
spine = go [] where go xs (CApp f a) = go (a:xs) f; go xs f = (f,xs)
app :: String -> [Core] -> Core
app f = foldl CApp (CVar f)
children :: Core -> [Core]
children e = case e of
  CApp a b -> [a,b]; CLet _ a b -> [a,b]; CIf a b c -> [a,b,c]
  CMk _ _ xs -> xs; CTagEq _ _ x -> [x]; CProj _ x -> [x]
  CLam _ x -> [x]; _ -> []
-- Preserve the existing vector kernel tier: its arithmetic-closure analysis
-- must continue to see original callbacks, not our general-entry guards.
vectorCallbacks :: Prog -> S.Set String
vectorCallbacks prog = close roots
  where
    nodes e = e : concatMap nodes (children e)
    calls ps b = S.fromList [f | e<-nodes b, (CVar f,args)<-[spine e],
                                 not (null args), f `notElem` ps, M.member f prog]
    roots = S.fromList [f | (_,(_,b))<-M.toList prog, e<-nodes b,
                            (CVar op,args)<-[spine e], "Vec." `isPrefixOf` op,
                            a<-args, (CVar f,_)<-[spine a], M.member f prog]
    close seen = let next=seen `S.union` S.unions [calls ps b | f<-S.toList seen, let (ps,b)=prog M.! f]
                 in if next==seen then next else close next

-- Scalar workers, with the notes for the assembly. Field workers are made on
-- typed Core (Core.Typed.FieldWorkers) and reach this pass as checked
-- functions like any other.
workerizeWithProducts :: ProductParameters -> Bool -> Prog -> (Prog,[String],ScalarSignatures)
workerizeWithProducts products scalars prog =
  let (q,sigs,bridge) = if scalars then scalarWorkers (checkedKinds prog products) prog else (prog,M.empty,noAgreement)
  -- forced with the result, so the agreement check runs whether or not the
  -- notes are printed
  in bridge `seq` (q,["# private workers: scalar="++show (M.size sigs)] ++ [bridgeNote bridge | scalars], sigs)

-- Ordered parameter/result representations, recorded when the worker is
-- chosen. Consumers must not infer this ABI from an already-rewritten body.
type ScalarSignatures = M.Map String ([Kind], Kind)

-- A scalar worker's signature comes from its checked interface
-- (docs/2026-11-08-P2-SIGNATURE-BRIDGE.md, docs/2026-12-05-PIPELINE-STEP-4.md):
-- every member of the component must be checked as all raw words, and the kind
-- checker (KernelKinds.verifyComponent) must accept every member body under
-- those kinds. Nothing is inferred from erased Core: a component with an
-- incomplete checked interface has no worker. Checked kinds the bodies
-- contradict stop the compile.
newtype Agreement = Agreement { agreed :: Int }

noAgreement :: Agreement
noAgreement = Agreement 0

-- For tests: the scalar worker pass with explicit checked kinds.
scalarWorkersWith :: CheckedKinds -> Prog -> (Prog,ScalarSignatures,Agreement)
scalarWorkersWith = scalarWorkers

bridgeNote :: Agreement -> String
bridgeNote a = "# signature bridge: checked=" ++ show (agreed a)

scalarWorkers :: CheckedKinds -> Prog -> (Prog,ScalarSignatures,Agreement)
scalarWorkers checked prog = (M.union wrapped workers,M.mapKeys worker chosen,bridge)
  where
    -- The fragment has no allocation, managed projections, unknown callbacks
    -- or foreign calls. Bool values retain the normal immutable ABI.
    dependencies bound e = case spine e of
      (CVar h, args@(_:_)) | S.notMember h bound,
        Just (params, _) <- M.lookup h prog, length args == length params,
        S.notMember (worker h) bound -> S.insert h <$> arguments args
      (CVar h, [a,b]) | S.notMember h bound, M.notMember h prog, h `elem` ops -> arguments [a,b]
      (CVar h, [CInt _]) | h == entryTickName, S.notMember h bound -> Just S.empty
      _ -> case e of
        CVar n | S.member n bound -> Just S.empty
        CInt _ -> Just S.empty
        CMk 1 _ [] -> Just S.empty
        CTagEq 1 _ x -> dependencies bound x
        CLet n a b -> S.union <$> dependencies bound a <*> dependencies (S.insert n bound) b
        CIf c a b -> arguments [c,a,b]
        CErr _ -> Just S.empty
        _ -> Nothing
      where arguments xs = S.unions <$> traverse (dependencies bound) xs

    blocked = vectorCallbacks prog
    candidate n (ps,b)
      | S.member n blocked || null ps || length ps > arityCeiling || M.member (worker n) prog = Nothing
      | otherwise = dependencies (S.fromList ps) b
    graph = M.mapMaybeWithKey candidate prog
    edges n = graph M.! n
    components = stronglyConnComp [(n,n,S.toList callees) | (n,callees) <- M.toAscList graph]

    -- Process recursive components together, with callees first. A loop
    -- that reaches a foreign, unsupported or untyped callee stays general.
    closed allowed = foldl' keep S.empty components
      where
        keep accepted component
          | members `S.isSubsetOf` allowed && external `S.isSubsetOf` accepted = S.union members accepted
          | otherwise = accepted
          where members = S.fromList (flattenSCC component)
                external = S.unions (map edges (S.toList members)) `S.difference` members
    eligible = closed (M.keysSet graph)
    loops = [n | CyclicSCC ns <- components, n <- ns, S.member n eligible]
    reachable seen [] = seen
    reachable seen (n:rest)
      | S.member n seen = reachable seen rest
      | otherwise = reachable (S.insert n seen) (S.toList (edges n) ++ rest)

    -- Solve kinds only for functions used by eligible scalar loops. Each
    -- source has one worker at most. The hosted compiler-cost gate applies
    -- regardless of function names, body size or the number of peers.
    wanted = reachable S.empty loops
    (signatures, bridge) = foldl' solve (M.empty, noAgreement) components
    solve (known, b) component
      | S.disjoint members wanted = (known, b)
      | M.size imports /= S.size external = (known, b)
      | otherwise = case fromChecked of
          Just sigs
            | verifyComponent prog sigs imports -> (M.union sigs known, b { agreed = agreed b + M.size sigs })
            | otherwise -> error ("signature bridge: the checked interfaces say " ++ show sigs
                                  ++ " but the bodies cannot be verified under them")
          Nothing -> (known, b)
      where names = flattenSCC component
            members = S.fromList names
            external = S.unions (map edges names) `S.difference` members
            imports = M.restrictKeys known external
            scalarKinds (ks,r) = KI `elem` ks && all (`elem` [KI,KB]) (r:ks)
            -- the authority: every member's checked interface is all raw words
            fromChecked = do
              sigs <- M.fromList <$> traverse full names
              if all scalarKinds (M.elems sigs) then Just sigs else Nothing
            full n = do
              (cks, cr) <- M.lookup n checked
              (ps, _) <- M.lookup n prog
              ks <- sequence cks
              r <- cr
              if length ks == length ps then Just (n, (ks, r)) else Nothing
    chosen = M.restrictKeys signatures (reachable S.empty (filter (`M.member` signatures) loops))
    worker n = prefix++"scalar."++n
    raw (CInt n) = app "$scalar.unbox" [CInt n]
    raw e = case spine e of
      (CVar h,args@(_:_)) | M.member h chosen -> app (worker h) (map raw args)
      (CVar h,[a,b]) | M.notMember h prog, h `elem` ops -> app ("$scalar."++h) [raw a,raw b]
      _ -> case e of
        CLet n a b -> CLet n (raw a) (raw b); CIf a b c -> CIf (raw a) (raw b) (raw c)
        CTagEq t v x -> CTagEq t v (raw x); _ -> e
    -- A worker that calls itself keeps one tick per iteration: Codegen.Placement
    -- drops the inlined callees' ticks after lowering.
    workers = M.fromList [(worker n,(ps,raw b)) | (n,_)<-M.toList chosen, let (ps,b)=prog M.! n]
    wrapped = M.mapWithKey (\n def@(ps,b) -> case M.lookup n chosen of
      Nothing -> def
      Just (ks,r) ->
        let boolValue p=CIf (CTagEq 1 1 (CVar p)) (CMk 1 1 []) (CMk 1 0 [])
            args=[if k==KI then app "$scalar.unbox" [CVar p] else boolValue p | (p,k)<-zip ps ks]
            result=app (worker n) args
            boxed=if r==KI then app "$scalar.box" [result] else result
            valid p KI=app "$scalar.isInt" [CVar p]
            valid p _=CIf (CTagEq 1 0 (CVar p)) (CMk 1 1 []) (CTagEq 1 1 (CVar p))
            -- Bool equality in a worker is pointer equality. Base codegen
            -- must emit these CMk Bools as the SAME runtime singletons used
            -- by comparisons, including across separately compiled units.
            condition=foldr (\(p,k) yes -> CIf (valid p k) yes (CMk 1 0 [])) (CMk 1 1 []) (zip ps ks)
            guarded=CIf condition boxed b
        in (ps,guarded)) prog

-- A scalar worker that calls itself keeps one tick per iteration: its entry
-- tick is emitted by codegen, and Codegen.Placement drops the inlined callees'
-- ticks after lowering, for workers and non-worker self loops alike.
