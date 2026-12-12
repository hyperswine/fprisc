{-# LANGUAGE LambdaCase #-}
-- Core analysis utilities: alpha equality, private-name scoping, fusion policy & safety.
module Core.Analysis
  ( sameFunction, qualifyPrivate, programNames,
    safePrimitives, trapFreePrimitives, safePrimitiveArity
  ) where

import Core.Syntax
import Core.Primitives
import Data.List (isSuffixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- Alpha equality (formerly Core.Analysis)
sameFunction :: ([Name], Core) -> ([Name], Core) -> Bool
sameFunction (ps,a) (qs,b)=length ps==length qs && go (M.fromList (zip ps [0..])) (M.fromList (zip qs [0..])) (length ps) a b
  where
    go left right next x y=case (x,y) of
      (CVar a,CVar b)->case (M.lookup a left,M.lookup b right) of
        (Just i,Just j)->i==j
        (Nothing,Nothing)->a==b
        _->False
      (CApp a b,CApp c d)->go left right next a c && go left right next b d
      (CLet n a b,CLet m c d)->go left right next a c && go (M.insert n next left) (M.insert m next right) (next+1) b d
      (CLam ps a,CLam qs b)->length ps==length qs && go
        (M.union (M.fromList (zip ps [next..])) left) (M.union (M.fromList (zip qs [next..])) right) (next+length ps) a b
      (CIf a b c,CIf d e f)->go left right next a d && go left right next b e && go left right next c f
      (CMk t k as,CMk u l bs)->t==u && k==l && length as==length bs && and (zipWith (go left right next) as bs)
      (CTagEq t k a,CTagEq u l b)->t==u && k==l && go left right next a b
      (CProj i a,CProj j b)->i==j && go left right next a b
      _->x==y

-- Private-name scoping (formerly Core.Analysis)
qualifyPrivate :: String -> S.Set Name -> Prog -> Prog
qualifyPrivate prefix shared input=M.fromList
  [(rename n,(ps,go (S.fromList ps) body)) | (n,(ps,body))<-M.toList input]
  where
    mapping=M.fromList [(n,prefix++n) | n<-M.keys input,n `S.notMember` shared]
    rename n=M.findWithDefault n n mapping
    go bound e=case e of
      CVar n | n `S.notMember` bound->CVar (rename n)
      CApp a b->CApp (go bound a) (go bound b)
      CLam ps b->CLam ps (go (bound<>S.fromList ps) b)
      CLet n a b->CLet n (go bound a) (go (S.insert n bound) b)
      CIf a b c->CIf (go bound a) (go bound b) (go bound c)
      CMk t k xs->CMk t k (map (go bound) xs)
      CTagEq t k x->CTagEq t k (go bound x)
      CProj i x->CProj i (go bound x)
      _->e

programNames :: Prog -> S.Set Name
programNames p=M.keysSet p<>S.unions [S.fromList ps<>names body | (ps,body)<-M.elems p]
  where
    names e=case e of
      CVar n->S.singleton n
      CApp a b->names a<>names b
      CLam ps b->S.fromList ps<>names b
      CLet n a b->S.insert n (names a<>names b)
      CIf a b c->names a<>names b<>names c
      CMk _ _ xs->S.unions (map names xs)
      CTagEq _ _ x->names x
      CProj _ x->names x
      _->S.empty

-- Fusion policy (formerly Core.Analysis)
bitwisePrimitives :: [String]
bitwisePrimitives = ["band","bor","bxor"]

safePrimitives :: [String]
safePrimitives = [op | op<-uPrims,op/="/"]
  ++[op | width<-[Float64,Float32],op<-fPrimsOf width,not ("/" `isSuffixOf` op)]
  ++["and","or","not","and2","or2"]
  ++bitwisePrimitives

-- What cannot trap at all: comparisons, Boolean operators, bitwise ops, and
-- float arithmetic other than division. band/bor/bxor are total on exact Int
-- (including T_BIGINT): they may allocate a bignum result but never trap on a
-- well-typed Int. FusionSafety is an effect-order judgement, not a no-heap
-- one, so allocation does not make them unsafe to fuse. Int +, - and * trap on overflow.
trapFreePrimitives :: [String]
trapFreePrimitives = ["==","!=","<",">","<=",">="]
  ++[op | width<-[Float64,Float32],op<-fPrimsOf width,not ("/" `isSuffixOf` op)]
  ++["and","or","not","and2","or2"]
  ++bitwisePrimitives

-- Arity of a fusion-safe primitive, including total HAL bitwise ops that are
-- not core primArities entries.
safePrimitiveArity :: String -> Maybe Int
safePrimitiveArity name
  | name `elem` bitwisePrimitives = Just 2
  | otherwise = lookup name primArities
