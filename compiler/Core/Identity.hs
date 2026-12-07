{-# LANGUAGE BangPatterns #-}
-- Term identities have their own supply; they never consume inference type IDs.
module Core.Identity (Namespace(..), BinderId(..), ExprId(..), distinctBinderIds, freshLocalName) where
import Control.Monad.ST (ST, runST)
import Data.Array.ST (STUArray, newArray, readArray, writeArray)
import qualified Data.Set as S

newtype Namespace = Namespace String deriving (Eq, Ord, Show)
data BinderId = BinderId !Namespace !Int deriving (Eq, Ord, Show)
data ExprId = ExprId !Namespace !Int deriving (Eq, Ord, Show)

-- | Whether no binder identity occurs twice. The verifiers ask this of every
-- binder of a program after each stage. Identities of one namespace (the
-- usual case) are marked in a bit array over their range, which keeps nothing
-- per identity; mixed namespaces, or a range much wider than the list, take
-- a set.
distinctBinderIds :: [BinderId] -> Bool
distinctBinderIds []=True
distinctBinderIds ids@(BinderId space first:_)=case extent 0 first first ids of
  Just (count,lo,hi) | hi-lo<64*count+65536->runST (bits lo hi>>=(`markAll` ids))
  _->length ids==S.size (S.fromList ids)
  where
    extent :: Int -> Int -> Int -> [BinderId] -> Maybe (Int,Int,Int)
    extent !n !lo !hi []=Just (n,lo,hi)
    extent !n !lo !hi (BinderId s i:rest)
      | s==space=extent (n+1) (min lo i) (max hi i) rest
      | otherwise=Nothing

bits :: Int -> Int -> ST s (STUArray s Int Bool)
bits lo hi=newArray (lo,hi) False

-- marks each identity, and answers False at the first one already marked
markAll :: STUArray s Int Bool -> [BinderId] -> ST s Bool
markAll _ []=pure True
markAll seen (BinderId _ i:rest)=do
  old<-readArray seen i
  if old then pure False else writeArray seen i True>>markAll seen rest

-- At a named output boundary a local must not capture a callable entry.
-- The caller supplies its own counter so independent passes retain their
-- existing deterministic names when there is no collision.
freshLocalName :: Monad m => String -> (String -> Bool) -> m Int -> m String
freshLocalName prefix reserved next = choose
  where choose = do
          n <- next
          let name = prefix ++ show n
          if reserved name then choose else pure name
