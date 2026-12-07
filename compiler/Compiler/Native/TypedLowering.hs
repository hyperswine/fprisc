-- The typed lowering of a unit (docs/2026-11-08-P2-TYPED-LOWERING-SLICE-1.md,
-- docs/2026-12-07-PIPELINE-STEP-6-ONE-LOWERING.md): the census of its
-- checked definitions and the native function of each, from its typed body
-- with Codegen.LowerTyped. These are the functions the unit emits.
module Compiler.Native.TypedLowering (Lowered (..), typedFunctions) where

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
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- Each builder captures a checked function or its placed region body.
data Lowered = Lowered
  { loweredCensus :: String,
    loweredS1 :: Int,
    loweredBuilders :: M.Map String Typed.FunctionBuilder,
    loweredPlaced :: S.Set String }

-- Prefer the emitted program and imported templates when resolving local
-- calls. Region placement supplies replacement bodies and generated helpers.
typedFunctions :: Policy -> M.Map String Int -> Native.NativeCore -> Maybe RT.Program -> S.Set String -> Prog -> Lowered
typedFunctions policy ext native regions emitted local =
  Lowered (censusNote (census known functions)) (S.size s1)
    (M.union regionBuilders plainBuilders) (M.keysSet regionBuilders)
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
    regionBuilders = M.map (\rf r h -> Typed.lowerRegionFn r policy layout calls ext h rf) fromRegions
    plainBuilders = M.map (\fn r h -> Typed.lowerFn r policy layout calls ext h fn)
      (M.restrictKeys functions (s1 `S.difference` M.keysSet fromRegions))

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
