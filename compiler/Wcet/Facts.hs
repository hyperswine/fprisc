-- Wcet.Facts: what the compiler tells the cycle analysis about the machine
-- code it wrote, as a file beside the assembly (`fpr compile
-- --wcet-facts=FILE`, which `fpr wcet` passes). Everything here is either a
-- thing the compiler proved or a label the analysis checks against the
-- linked image; nothing is an estimate.
module Wcet.Facts
  ( Facts (..), FunctionFacts (..), Parameter (..), LoopMeasure (..), Rare (..), RareCause (..), renderFacts, readFacts,
  ) where

import Codegen.Target.Common (RareCause (..))
import qualified Diagnostic.JSON as Write
import Wcet.Json

data Facts = Facts {factsFunctions :: [FunctionFacts]}
  deriving (Eq, Show)

data FunctionFacts = FunctionFacts
  { ffName :: String,
    ffSymbol :: String, -- its linker symbol
    ffRoot :: Bool, -- written in the program, not in the prelude or a module
    ffParameters :: [Parameter],
    ffResult :: Maybe String,
    ffPrecondition :: Bool, -- the signature restricts its arguments
    ffMeasure :: Maybe LoopMeasure,
    ffRare :: [Rare],
    ffSmallCalls :: [String], -- runtime entries called (outside the rare paths) only on Ints proved small, with a small result
    ffSelfLoop :: [String], -- labels a self tail call jumps to
    ffBigLiteral :: Bool -- it holds an Int literal outside the small range
  }
  deriving (Eq, Show)

data Parameter = Parameter
  { paName :: String,
    paType :: Maybe String -- Nothing: not known
  }
  deriving (Eq, Show)

-- A verified linear measure: sum (coefficient * parameter) + constant. A
-- call in the group is made only where the measure is at least the floor,
-- and it lowers the measure by at least the step.
data LoopMeasure = LoopMeasure
  { lmCoefficients :: [(String, Integer)],
    lmConstant :: Integer,
    lmStep :: Integer,
    lmFloor :: Integer,
    lmMaximum :: Maybe Integer -- its greatest value the preconditions allow on entry
  }
  deriving (Eq, Show)

data Rare = Rare {rareLabel :: String, rareCause :: RareCause, rareCallee :: String}
  deriving (Eq, Show)

renderFacts :: Facts -> String
renderFacts (Facts fns) = Write.object [("schema_version", "1"), ("functions", "[\n" ++ rows ++ "\n]")] ++ "\n"
  where
    rows = foldr1' (\a b -> a ++ ",\n" ++ b) (map function fns)
    foldr1' f xs = if null xs then "" else foldr1 f xs
    str = Write.string
    strs = Write.array . map str
    maybeOr = maybe "null"
    truth b = if b then "true" else "false"
    function f = Write.object
      [ ("name", str (ffName f)), ("symbol", str (ffSymbol f)), ("root", truth (ffRoot f)),
        ("parameters", Write.array [Write.object [("name", str (paName p)), ("type", maybeOr str (paType p))] | p <- ffParameters f]),
        ("result", maybeOr str (ffResult f)), ("precondition", truth (ffPrecondition f)),
        ("measure", maybeOr measure (ffMeasure f)),
        ("rare", Write.array [Write.object [("label", str l), ("cause", cause c), ("callee", str e)] | Rare l c e <- ffRare f]),
        ("small_calls", strs (ffSmallCalls f)), ("self_loop", strs (ffSelfLoop f)), ("big_literal", truth (ffBigLiteral f)) ]
    measure m = Write.object
      [ ("coefficients", Write.array [Write.object [("parameter", str p), ("times", show k)] | (p, k) <- lmCoefficients m]),
        ("constant", show (lmConstant m)), ("step", show (lmStep m)), ("floor", show (lmFloor m)), ("maximum", maybeOr show (lmMaximum m)) ]
    cause c = case c of
      IntNotSmall -> str "int"
      IntNotSmallOrZero -> str "int-or-zero"
      EqNotSmall ps -> Write.array (map show ps)

readFacts :: String -> Either String Facts
readFacts src = do
  top <- parse src >>= fields ["schema_version", "functions"]
  version <- integer (top "schema_version")
  if version /= 1 then Left ("path facts of schema " ++ show version) else Right ()
  Facts <$> list function (top "functions")
  where
    function v = do
      f <- fields ["name", "symbol", "root", "parameters", "result", "precondition", "measure", "rare", "small_calls", "self_loop", "big_literal"] v
      FunctionFacts <$> text (f "name") <*> text (f "symbol") <*> bool (f "root") <*> list parameter (f "parameters")
        <*> orNull text (f "result") <*> bool (f "precondition") <*> orNull measure (f "measure") <*> list rare (f "rare")
        <*> list text (f "small_calls") <*> list text (f "self_loop") <*> bool (f "big_literal")
    parameter v = do f <- fields ["name", "type"] v; Parameter <$> text (f "name") <*> orNull text (f "type")
    measure v = do
      f <- fields ["coefficients", "constant", "step", "floor", "maximum"] v
      LoopMeasure <$> list coefficient (f "coefficients") <*> integer (f "constant") <*> integer (f "step") <*> integer (f "floor") <*> orNull integer (f "maximum")
    coefficient v = do f <- fields ["parameter", "times"] v; (,) <$> text (f "parameter") <*> integer (f "times")
    rare v = do f <- fields ["label", "cause", "callee"] v; Rare <$> text (f "label") <*> cause (f "cause") <*> text (f "callee")
    cause v = case v of
      String "int" -> Right IntNotSmall
      String "int-or-zero" -> Right IntNotSmallOrZero
      Array xs -> EqNotSmall . map fromInteger <$> mapM natural xs
      _ -> Left "unknown cause of a rare path"
