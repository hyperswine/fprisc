module Compiler.Compile.TypedReport
  ( prepareTypedInput,
    reportTypedLowering,
    directCheck,
    checkBuiltinWidth,
    reportTurns,
  )
where

import Codegen (Emission (..), Target (..), TypedUse (..), foreignEntries, planRewrites, tgtName, tgtPolicy)
import Codegen.IR (Fn)
import Codegen.Lower (Prim)
import Codegen.LowerTyped (Rewrites)
import Compiler.CommandLine (CompileArguments (..))
import qualified Compiler.Native.Regions as Regions
import qualified Compiler.Native.TypedLowering as TypedLowering
import qualified Compiler.Options as Options
import Control.Monad (unless, when)
import Core.Syntax (Core (..), Prog)
import Data.List (intercalate, isPrefixOf)
import qualified Data.Map.Lazy as ML
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)

-- The manual Builtin RV32 runtime does not provide Base's boxed numeric
-- ABI. Refuse before code generation, including imported definitions and
-- unsaturated primitives. Base RV32 supports these through runtime boxes.
builtinWideFloat :: Core -> Bool
builtinWideFloat = coreHasName $ \n ->
  any (`isPrefixOf` n) ["F64.", "F32.", "I64."]
    || n `elem` ["f64frombits", "f32frombits"]
    || i32WidePrimitive n
    || n `elem` map ("I32." ++) ["ofI64", "toI64", "toI64U"]

i32WidePrimitive :: String -> Bool
i32WidePrimitive n =
  n `elem` map ("I32." ++)
    [ "ofF32", "ofF32U", "ofF64", "ofF64U",
      "toF32", "toF32U", "toF64", "toF64U", "ofF32Bits", "toF32Bits"
    ]

coreHasName :: (String -> Bool) -> Core -> Bool
coreHasName test e = case e of
  CVar n -> test n
  CApp f a -> coreHasName test f || coreHasName test a
  CLam _ b -> coreHasName test b
  CLet _ a b -> coreHasName test a || coreHasName test b
  CIf c a b -> any (coreHasName test) [c, a, b]
  CMk _ _ xs -> any (coreHasName test) xs
  CTagEq _ _ a -> coreHasName test a
  CProj _ a -> coreHasName test a
  _ -> False

checkBuiltinWidth :: CompileArguments -> Prog -> IO ()
checkBuiltinWidth opts p = do
  when (oArc opts && any (coreHasName i32WidePrimitive . snd) (M.elems p)) $ do
    hPutStrLn stderr "I32 conversions with F32/F64 currently require the manual ABI; --arc/--raw bridge ownership adapters are not implemented"
    exitFailure
  when (oBuiltin opts && tgtName (oTarget opts) == "rv32" && any (builtinWideFloat . snd) (M.elems p)) $ do
    hPutStrLn stderr "profile builtin RV32: F64 and I64 require a 64-bit value ABI; F32 also requires the boxed Base runtime; I32 wide conversions require Base"
    exitFailure

directCheck :: String -> Emission -> IO ()
directCheck what emission = do
  strictCheck what (emScalarFallbacks emission)
  strictCheck what (emRefusals emission)
  where
    strictCheck label fallbacks = unless (null fallbacks) $ do
      hPutStrLn stderr ("typed-ir strict: " ++ label ++ ": " ++ show (length fallbacks) ++ " function(s) did not take the native backend:")
      mapM_ (\(n, r) -> hPutStrLn stderr ("  " ++ n ++ ": " ++ r)) fallbacks
      exitFailure

-- --cost: every boundary placed, by rule, and a count of the pure
-- groups declined; FPR_RECEIVE_NOTES=1 lists the declined ones too
-- (docs/2026-10-24-REGIONS-STAGE2.md)
reportTurns :: CompileArguments -> Options.CodegenOptions -> Options.DiagnosticOptions -> Regions.Result -> IO ()
reportTurns opts codegen diagnostic result =
  when (Options.diagReceiveNotes diagnostic || oCost opts) $ do
    let ns = Regions.resultNotes result
        declined = [n | n <- ns, "turn-regions (declined): " `isPrefixOf` n]
    mapM_ (hPutStrLn stderr) (if Options.diagReceiveNotes diagnostic then ns else filter (`notElem` declined) ns)
    when (not (Options.diagReceiveNotes diagnostic) && not (null declined)) $
      hPutStrLn stderr ("turn-regions: " ++ show (length declined) ++ " self-tail-call group(s) declined (unbounded or unproven state); FPR_RECEIVE_NOTES=1 lists them")
    when (not (Options.cgLoopRegions codegen) && any ("turn-regions (candidate): " `isPrefixOf`) ns) $
      hPutStrLn stderr "turn-regions: the candidates above are not placed (FPR_NO_LOOP_REGIONS=1)"

-- The typed lowering of a unit: every function it emits, lowered from its
-- typed body (docs/2026-12-07-PIPELINE-STEP-6-ONE-LOWERING.md). The ARC
-- profile is given none: its program is the ownership pass's Core.
prepareTypedInput :: Target -> Regions.Result -> S.Set String -> M.Map String Int -> Prog -> IO (TypedLowering.Lowered, Maybe (M.Map String (Fn, ([String], Core))), M.Map String (Rewrites -> M.Map String Prim -> Either String (Fn, ([String], Core))), S.Set String)
prepareTypedInput linkedTgt result emitted extArities local = do
  let placedNames = Regions.resultPlacedNames result
      lowered =
        TypedLowering.typedFunctions
          (planRewrites linkedTgt)
          (tgtPolicy linkedTgt)
          extArities
          (foreignEntries linkedTgt)
          (Regions.resultNative result)
          (Regions.resultTyped result)
          placedNames
          emitted
          local
  pure
    ( lowered,
      if tgtArc linkedTgt then Nothing else Just (ML.intersectionWith (,) (TypedLowering.loweredFns lowered) (TypedLowering.loweredCores lowered)),
      if tgtArc linkedTgt then M.empty else TypedLowering.loweredAgain lowered,
      placedNames `S.difference` TypedLowering.loweredPlaced lowered
    )

reportTypedLowering :: TypedLowering.Lowered -> String -> Emission -> IO ()
reportTypedLowering lowered label emission = do
  putStrLn (TypedLowering.loweredCensus lowered ++ " unit=" ++ label)
  let use = emTypedUse emission
      n = show . length
  putStrLn
    ( "# typed lowering: s1=" ++ show (TypedLowering.loweredS1 lowered)
        ++ " typed=" ++ n (tuTyped use)
        ++ " variant=" ++ n (tuVariant use)
        ++ " regions=" ++ show (S.size (TypedLowering.loweredPlaced lowered))
        ++ " core=" ++ n (tuCore use)
        ++ " refused=" ++ n (TypedLowering.loweredRefused lowered)
        ++ concat
          [ " refused_by=" ++ intercalate ";" (take 3 [f ++ ":" ++ why | (f, why) <- TypedLowering.loweredRefused lowered])
            | not (null (TypedLowering.loweredRefused lowered))
          ]
        ++ " unit=" ++ label
    )
