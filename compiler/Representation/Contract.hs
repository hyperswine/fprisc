{-# LANGUAGE DeriveAnyClass, DeriveGeneric #-}
-- Intent: Shared representation contract types (`Kind`, `Rep`) with `Binary`
-- and `NFData` instances so cache identity, layout, and codegen modules can
-- exchange scalar/layout representations without pulling in heavier modules.
module Representation.Contract (Kind(..),Rep(..)) where

import Control.DeepSeq (NFData)
import Data.Binary (Binary)
import GHC.Generics (Generic)

data Kind = Managed | RawWord | RawAddr | RawF64 | RawF32 deriving (Eq,Ord,Show,Generic,NFData,Binary)
data Rep = ScalarRep Kind | UniformRep | TextRep | DataRep Int | LayoutRep String deriving (Eq,Ord,Show,Generic,NFData,Binary)
