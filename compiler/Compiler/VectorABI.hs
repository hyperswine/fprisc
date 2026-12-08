-- Mirrors runtime/vec_layout.h. Keep native readers and column kernels on one
-- descriptor contract; word fields follow the two uint32_t header fields.
module Compiler.VectorABI
  (ElementOp(..),elementOpName,elementSourceName,elementOperation,elementCallbackArity,scalarKernelArgumentLimit,
   vectorTypeId,intRep,floatRep,intKind,f64Kind,f32Kind,
   lengthOffset,columnCountOffset,kindsOffset,columnsOffset,columnBaseOffset) where
vectorTypeId,intRep,floatRep :: Int
vectorTypeId=9006
intRep=1
floatRep=4
intKind,f64Kind,f32Kind :: Integer
intKind=1
f64Kind=3
f32Kind=7
lengthOffset,columnCountOffset,kindsOffset,columnsOffset,columnBaseOffset :: Int -> Int
lengthOffset _=8
columnCountOffset w=8+3*w
kindsOffset w=8+4*w
columnsOffset w=8+5*w
columnBaseOffset w=w

data ElementOp = Map | Filter | Fold deriving (Eq, Ord, Show, Enum, Bounded)

elementOpName :: ElementOp -> String
elementOpName Map = "map"
elementOpName Filter = "filter"
elementOpName Fold = "fold"

elementSourceName :: ElementOp -> String
elementSourceName op = "Vector.Lin." ++ elementOpName op

elementOperation :: String -> Maybe ElementOp
elementOperation name = lookup name [(elementSourceName op, op) | op <- [minBound .. maxBound]]

-- The callback receives an element and, for folds, the accumulator.
-- The source call additionally supplies the callback itself.
elementCallbackArity :: ElementOp -> Int
elementCallbackArity Fold = 2
elementCallbackArity _ = 1

-- Scalar specialization admits up to eight arguments including the element.
scalarKernelArgumentLimit :: Int
scalarKernelArgumentLimit = 8
