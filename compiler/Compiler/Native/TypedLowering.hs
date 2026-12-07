-- The typed lowering of a unit (docs/2026-11-08-P2-TYPED-LOWERING-SLICE-1.md,
-- docs/2026-12-07-PIPELINE-STEP-6-ONE-LOWERING.md): the census of its
-- checked definitions and the native function of each, from its typed body
-- with Codegen.LowerTyped. These are the functions the unit emits.
module Compiler.Native.TypedLowering (Lowered (..), typedFunctions) where

import Codegen.IR (Fn (..))
import Codegen.Lower (Prim)
import qualified Codegen.Lower as Lower
import qualified Codegen.LowerTyped as Typed
import Codegen.Policy (Policy)
import qualified Compiler.Native.Core as Native
import Compiler.Native.TypedCensus (census, censusNote, s1Functions)
import Compiler.DataLayout (Layouts (..), wideTup, i64StoreAt, i64Fields)
import Core.Typed.Pipeline (closedInput, closedLayouts)
import Core.Typed.Program (programTypes)
import Core.Typed.Syntax (TypeContext (..), Function (..))
import qualified Compiler.Native.Regions.Typed as RT
import qualified Core.Region.Syntax as R
import Core.Syntax (Core (..), Prog)
import Core.Alpha (canonical)
import qualified Data.Map.Strict as M
import qualified Data.Map.Lazy as ML
import qualified Data.Set as S
import Data.List (intercalate)

-- The typed native function of every S1 definition the unit emits: the
-- function emission emits (Codegen.nativeSelect).
data Lowered = Lowered
  { loweredCensus :: String,
    loweredS1 :: Int,
    loweredFns :: M.Map String Fn,
    loweredRefused :: [(String, String)],
    -- the S1 functions region placement rewrote that were lowered from
    -- placement's typed result
    loweredPlaced :: S.Set String,
    -- the Core each typed function's plan stands for
    loweredCores :: M.Map String ([String], Core),
    -- each typed function lowered again with other rewrites and
    -- primitives: emission's vector kernel sites (Codegen.nativeSelect)
    loweredAgain :: M.Map String (Typed.Rewrites -> M.Map String Prim -> Either String (Fn, ([String], Core))) }

-- `regions`: placement's typed result, `placed`: the definitions placement
-- rewrote. A placed S1 function whose typed region body is an ordinary
-- expression is lowered from that body.
-- `local` is the call table emission's erased lowering uses: the program
-- after the erased Mono and ownership passes plus the read-only imported
-- templates (Codegen: `context`). A function it defines that the placed
-- program does not (Mono's compatibility clones, an imported template), or
-- defines with another arity, is called as a local function there, so the
-- typed lowering's call table is that one first.
typedFunctions :: Typed.Rewrites -> Policy -> M.Map String Int -> M.Map String Prim -> Native.NativeCore -> Maybe RT.Program -> S.Set String -> S.Set String -> Prog -> Lowered
typedFunctions normalizes policy ext hal native regions placed emitted local =
  Lowered (censusNote (census known functions)) (S.size s1)
    (M.fromList [(n, fn) | (n, Right fn) <- allResults]) [(n, why) | (n, Left why) <- allResults]
    (S.fromList [n | (n, Right _) <- regionResults])
    -- lazy: read only for the few functions whose typed and erased native
    -- functions differ (a plan that lowered also plans)
    (ML.fromList
      ([ (n, either (const ([], CErr "typed lowering: no plan")) id (Typed.planRegionCore normalizes layout rf))
       | (n, Right _) <- regionResults, Just rf <- [M.lookup n fromRegions] ]
       ++ [ (n, either (const ([], CErr "typed lowering: no plan")) id (Typed.planCore normalizes layout fn))
          | (n, Right _) <- plainResults, Just fn <- [M.lookup n functions] ]))
    (M.fromList
      ([ (n, \r h -> (,) <$> Typed.lowerRegionFn r policy layout calls ext h rf <*> Typed.planRegionCore r layout rf)
       | (n, Right _) <- regionResults, Just rf <- [M.lookup n fromRegions] ]
       ++ [ (n, \r h -> (,) <$> Typed.lowerFn r policy layout calls ext h fn <*> Typed.planCore r layout fn)
          | (n, Right _) <- plainResults, Just fn <- [M.lookup n functions] ]))
  where
    (functions, prog, known, layout) = context ext native emitted
    s1 = s1Functions known functions
    calls = local `M.union` prog
    regionFns = maybe M.empty RT.programFunctions regions
    -- Any S1 function rewritten by region placement (Ordinary, LoopEntry,
    -- ReceiveEntry) AND any generated region helper whose source is in S1.
    fromRegions = M.fromList
      [ (n, rf)
      | (n, rf) <- M.toList regionFns
      , S.member (R.functionSourceName rf) s1
      , case R.functionBody rf of R.Original -> False; _ -> True ]
    regionResults = [(n, Typed.lowerRegionFn normalizes policy layout calls ext hal rf) | (n, rf) <- M.toList fromRegions]
    plainResults = [(n, Typed.lowerFn normalizes policy layout calls ext hal fn) | n <- S.toAscList s1, M.notMember n fromRegions, Just fn <- [M.lookup n functions]]
    allResults = regionResults ++ plainResults

-- the checked functions the unit emits, the boundary program with the
-- constructor stubs emission adds (Compile.erasedConstructorStubs), the
-- known names, and the constructor layout
context :: M.Map String Int -> Native.NativeCore -> S.Set String -> (M.Map String Function, Prog, String -> Bool, Typed.Layout)
context ext native emitted = (functions, prog, known, layout)
  where
    definitions = M.restrictKeys (Native.nativeDefinitions native) emitted
    functions = M.map Native.checkedFunction definitions
    source = Native.nativeProgram native
    stubs = M.fromList
      [ (name, if arity == 0 then ([], CMk tid var []) else (params, CMk tid var (i64StoreAt (i64Fields layouts name) (map CVar params))))
      | (name, (tid, var, arity)) <- M.toList (constructorLayouts layouts), M.notMember name source,
        let params = ["x" ++ show i | i <- [1 .. arity]] ]
    prog = source `M.union` stubs
    known n = M.member n prog || M.member n ext
    closed = Native.nativeClosed native
    layouts = closedLayouts closed
    TypeContext _ constructors = programTypes (closedInput closed)
    -- erasure's constructor layout: the declared ones, then the wide tuples
    layout = Typed.Layout (\n -> maybe (wideTup n) Just (M.lookup n (constructorLayouts layouts))) (M.keys constructors) (shapeLayouts layouts) (i64Fields layouts)
