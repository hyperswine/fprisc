-- Checked callbacks shared by list and vector fusion. A stored partial
-- application has already evaluated its operands. Only lexical references
-- and literals can be copied out of that binding without changing effects.
module Core.Typed.FusionCallback
  (Callback(..), aliasesOf, callbackFor, invoke, generated, local, bind, apply,
   lookupTemplate, freshComposite, stageCaptures) where

import Core.Identity
import Core.Typed.Callback.Model
import Core.Typed.Callback.Catalog
import Core.Typed.Close
import Core.Typed.Syntax
import Core.Typed.Walk (mapChildrenM)
import Data.Functor.Const (Const(..))
import Ownership.TypeShape (linShapeT)
import Type.Syntax
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Callback=Callback Target Expr [(Expr,Scheme)] Int [Expr]

generated :: [String] -> Expr -> Type -> Node -> Expr
generated linears old ty node=Expr ty (linShapeT linears ty) Generated (exprOffset old) node

reference :: [String] -> Expr -> Binder -> Type -> Expr
reference linears old b ty=generated linears old ty (Var (Local (binderId b)))

local :: [String] -> Expr -> Binder -> Expr
local linears old b=reference linears old b (binderType b)

bind :: [String] -> Expr -> (Binder, Expr) -> Expr -> Expr
bind linears old (b,rhs) body=generated linears old (exprType body) (Let b rhs body)

apply :: [String] -> Expr -> Expr -> Expr -> Expr
apply linears old fn arg=case exprType fn of
  TFn _ result->generated linears old result (Apply fn arg)
  _->error "typed fusion: checked callback lost its arrow"

aliasesOf :: ClosedFunction -> M.Map BinderId Expr
aliasesOf input=M.unions [bindings (functionBody f) | f<-closedRoot input:map codeAsFunction (M.elems (closedCode input))]
  where
    bindings e=(case exprNode e of Let b rhs _->M.singleton (binderId b) rhs;_->M.empty)
      <>getConst (mapChildrenM (Const . bindings) e)

lookupTemplate :: Catalog -> M.Map CodeId CodeFunction -> Target -> Maybe Template
lookupTemplate snapshot added key=case key of
  CodeTarget label | Just code<-M.lookup label added ->
    Just (Template (codeCaptures code) (codeParameters code) (codeBody code) (codeContract code) (codeKind code))
  _->M.lookup key (catalogTemplates snapshot)

callbackFor :: [String] -> M.Map BinderId Expr -> (Target -> Maybe Template)
  -> Int -> M.Map BinderId Binder -> Expr -> Maybe Callback
callbackFor linears aliases template arity scope expr=do
  let (original,arguments)=applicationSpine expr
      (resolved,prefix)=applicationSpine (resolve S.empty original)
      leading=prefix++arguments
      -- Keep the use's instantiation and each captured argument's scheme.
      head'=generated linears resolved (foldr (TFn . exprType) (exprType expr) leading) (exprNode resolved)
  (target,captured)<-case exprNode head' of
    Var (Global name _)->Just (RootTarget name,[])
    ClosureValue key ids->do
      bs<-mapM (`M.lookup` scope) ids
      pure (CodeTarget key,[(local linears head' b,binderScheme b) | b<-bs])
    _->Nothing
  Template caps ps _ _ kind<-template target
  if kind `elem` [ClosureCode,EntryCode] && (kind/=EntryCode || null captured)
     && length caps==length captured && length ps==length leading+arity
    then Just (Callback target head' (captured++map ordinary leading) (length captured) leading)
    else Nothing
  where
    ordinary x=(x,case exprNode (unNote x) of
      Var (Local uid) | Just b<-M.lookup uid scope->binderScheme b
      _->Forall [] [] (exprType x))
    resolve seen e=case exprNode (unNote e) of
      Var (Local uid) | uid `S.notMember` seen,Just rhs<-M.lookup uid aliases,
        let (head',args)=applicationSpine rhs,all ready args->
          let value=resolve (S.insert uid seen) head'
          in case exprNode (unNote value) of
            Var (Global _ _)->foldl (apply linears e) value args
            ClosureValue {}->foldl (apply linears e) value args
            _->e
      _->e
    ready e=case exprNode (unNote e) of
      Var (Local _)->True
      IntValue _->True;StringValue _->True;BoolValue _->True
      _->False

invoke :: [String] -> Expr -> Callback -> [Binder] -> [Expr] -> Expr
invoke linears old (Callback key head' original capCount leading) captures args=case key of
  CodeTarget label->generated linears old result (CodeCall label (map binderId (take capCount captures))
    (zipWith (\b x->reference linears old b (exprType x)) (drop capCount captures) leading++args))
  RootTarget _->foldl (apply linears old) head'
    (zipWith (\b (x,_)->reference linears old b (exprType x)) captures original++args)
  where
    result=foldl next (exprType head') (leading++args)
    next (TFn _ r) _=r
    next _ _=error "typed fusion: callback lost its checked result"

freshComposite :: String -> Catalog -> String -> String -> Int -> Int -> (CodeId,Namespace,Int)
freshComposite family snapshot namespace owner count=choose
  where
    choose n=
      let base="$typed."++family++"."++show n++"."++show (length owner)++"."++owner
          ns=Namespace (namespace++"/"++family++"/"++owner++"/"++show n)
          reserved=base:[base++".$"++show i | i<-[0..count]]
      in if ns `S.member` catalogNamespaces snapshot || any (`S.member` catalogNames snapshot) reserved
         then choose (n+1) else (CodeId base,ns,n+1)

stageCaptures :: [String] -> Namespace -> (Int -> String) -> Int -> [(Expr,Scheme)] -> [(BinderId,[(Binder,Expr)])]
stageCaptures linears ns spelling offset=zipWith stage [offset..]
  where
    stage i (value,scheme)=case exprNode (unNote value) of
      Var (Local uid)->(uid,[])
      _->let binding=Binder (BinderId ns i) (spelling i) scheme (linShapeT linears (exprType value))
         in (binderId binding,[(binding,value)])
