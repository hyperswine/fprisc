{-# LANGUAGE DeriveAnyClass, DeriveGeneric #-}
module Representation.Contract (Kind(..),Rep(..)) where

import Control.DeepSeq (NFData)
import Data.Binary (Binary)
import GHC.Generics (Generic)

data Kind = Managed | RawWord | RawAddr | RawF64 | RawF32 deriving (Eq,Ord,Show,Generic,NFData,Binary)
data Rep = ScalarRep Kind | UniformRep | TextRep | DataRep Int | LayoutRep String deriving (Eq,Ord,Show,Generic,NFData,Binary)
