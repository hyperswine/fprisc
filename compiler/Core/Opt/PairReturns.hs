-- The private register-result convention's naming contract. A return twin
-- (`$worker.retN.f`, made on typed Core: Core.Typed.ProductReturns,
-- Core.Typed.VariantReturns) answers N words in registers; lowering reads
-- the width from the name. The erased pass that made such twins is gone.
module Core.Opt.PairReturns (productWorkerWidth) where
import Core.Syntax (Name)
import Data.List (stripPrefix)
import Text.Read (readMaybe)

productWorkerWidth :: Name -> Maybe Int
productWorkerWidth name = do
  rest <- stripPrefix "$worker.ret" name
  let (digits, suffix) = break (== '.') rest
  n <- readMaybe digits
  -- ret1 deliberately uses the ordinary value convention, not TProduct 1.
  if n >= 2 && n <= 8 && not (null suffix) && digits == show n then Just n else Nothing
