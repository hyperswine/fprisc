-- Common admission contract for public native entries. Stack accounting
-- supplies a physical peak and heap accounting supplies allocation demand.
module Resource.NativeBudget (Resource(..), flagName, parseLimit, admitEntries) where

import Codegen.IR (CodeSymbol(..))
import Control.Monad (unless, when)
import qualified Data.Set as S
import Text.Read (readMaybe)

data Resource = Stack | Heap

resourceName :: Resource -> String
resourceName Stack = "stack"
resourceName Heap = "heap"

flagName :: Resource -> String
flagName resource = "--" ++ resourceName resource ++ "-budget"

validLimit :: Resource -> Integer -> Bool
validLimit Stack n = n > 0
validLimit Heap n = n > 0 && n < 2^(64::Int)

parseLimit :: Resource -> Bool -> String -> Either String Integer
parseLimit resource native raw
  | native, all (`elem` ['0'..'9']) raw, Just n <- readMaybe raw, validLimit resource n = Right n
  | otherwise = Left (flagName resource ++ " needs a positive " ++ width ++ "decimal byte count and native compilation")
  where width = case resource of Stack -> ""; Heap -> "RV64 "

admitEntries :: Resource -> Integer -> [CodeSymbol]
             -> (CodeSymbol -> Maybe (Either String a))
             -> (a -> Either String Integer)
             -> Either String [(CodeSymbol,a,Integer)]
admitEntries resource limit roots lookupBound requiredBytes = do
  unless (validLimit resource limit) (Left (label ++ case resource of
    Stack -> " must be a positive byte count"
    Heap -> " must fit a positive RV64 byte count"))
  when (null roots) (Left (label ++ " has no public callback entries"))
  unless (S.size (S.fromList roots) == length roots) (Left (label ++ " has duplicate public callback entries"))
  traverse admit roots
  where
    label = resourceName resource ++ " budget"
    admit symbol = do
      let prefix = label ++ " " ++ codeName symbol ++ ": "
      bound <- case lookupBound symbol of
        Nothing -> Left (prefix ++ "missing native entry")
        Just (Left why) -> Left (prefix ++ "UNPROVED " ++ why)
        Just (Right value) -> Right value
      bytes <- requiredBytes bound
      if bytes <= limit then Right (symbol,bound,bytes)
        else Left (prefix ++ "needs " ++ show bytes ++ " bytes, limit " ++ show limit)
